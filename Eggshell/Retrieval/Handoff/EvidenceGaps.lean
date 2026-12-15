module
public import Eggshell.Retrieval.Handoff.Discovery

@[expose] public section
namespace Eggshell.Plugin.EvidenceGaps
open Lean Synapses CanonicalSource SelectedLocationEvidence

/-- Only completed postings are consulted. Neither a partial walk nor a
matched spelling can introduce an owner or a source into the graph. -/
abbrev Address := String × Key

def anchors (prepared : Array Recommend.Prepared) (plan : Transport.Plan) :
    Std.HashMap Address Nat := Id.run do
  let mut result := {}
  for db in prepared, walk in plan.results do
    for hint in walk.fileHints do
      let some r := hint.target.source? | continue
      let some file := r.file? | continue
      let rank := hint.priority
      -- The first neighborhood is only a hint, never a claim that the
      -- rest of a long reference has been read or transported.
      for n in [r.first:min (r.last + 1) (r.first + 32)] do
        let key : Address := (db.source.head.identity,⟨file,n⟩)
        result := Std.HashMap.insert result key (min (Std.HashMap.getD result key rank) rank)
  return result

/-- Fold prose and compound names onto the same adjacent components.
No repository names, tool grammar or programming language dictionary. -/
def components (words : Array String) : Array String := Id.run do
  let mut out := #[]
  for i in [:words.size] do
    let mut token := ""
    for j in [i:min words.size (i+3)] do
      token := token ++ words[j]!
      if token.length >= 3 then out := out.push (if i == j then token else "+" ++ token)
  return out

def terms (question : String) := components (QueryLiterals.identifiers question).flatten.toArray

/-- Prose can describe a compound name in several words. Adjacent words
in a comment are not a compound identifier in the evidence. -/
def symbols (line : String) : Array String := Id.run do
  let mut out := #[]
  for word in line.splitToList (fun c => !QueryLiterals.nameChar c && c != '-') do
    if word.length < 3 then continue
    out := out ++ components (IdentifierParts.parts (fun _ => false) word).toArray
  return out

structure Hint where
  words : Array String
  graph : Option Nat

/-- A single read witnesses the whole excerpt. A blank line separates
paragraphs unless both sides still belong to the same indented region. -/
def neighborhood (rows : Array StoredRow) (i : Nat) : Array StoredRow := Id.run do
  let some pivot := rows[i]? | return #[]
  let indent := fun (r : StoredRow) => (r.code.takeWhile Char.isWhitespace).utf8ByteSize
  let mut lo := i
  let mut hi := i+1
  for _ in [:16] do
    if lo == 0 then break
    let some r := rows[lo-1]? | break
    if r.key.file != pivot.key.file || r.key.line+(i-lo+1) != pivot.key.line then break
    if r.code.trimAscii.isEmpty then break
    lo := lo-1
  for _ in [:16] do
    let some r := rows[hi]? | break
    if r.key.file != pivot.key.file || r.key.line != pivot.key.line+(hi-i) then break
    if r.code.trimAscii.isEmpty then break
    hi := hi+1
  -- No natural boundary in this run. Keep both sides of the cue.
  if hi-lo > 24 then return rows.extract (max lo (i-8)) (min hi (i+9))
  -- Extend an embedded paragraph through the enclosing indentation.
  let some head := rows[lo]? | return #[]
  let depth := indent head
  if depth > 0 && lo >= 2 then
    let mut cursor := lo-1
    while cursor > 0 && i-cursor < 16 do
      let some r := rows[cursor-1]? | break
      if r.key.file != pivot.key.file || r.key.line+(i-cursor+1) != pivot.key.line ||
          r.code.trimAscii.isEmpty then break
      cursor := cursor-1
      if indent r < depth then lo := cursor
    if rows[lo]?.any (fun r => indent r < depth) then
      while hi-i <= 16 do
        let some r := rows[hi]? | break
        if r.key.file != pivot.key.file || r.key.line != pivot.key.line+(hi-i) then break
        hi := hi+1
        if !r.code.trimAscii.isEmpty && indent r < depth then break
  return rows.extract lo hi

def eligible (visible : Std.HashSet Key) (ack : Std.HashSet String)
    (r : StoredRow) : Bool :=
  !visible.contains r.key && (ack.isEmpty || !ack.contains (Delivery.rowKey r.key))

theorem fresh_only (visible : Std.HashSet Key) (ack : Std.HashSet String)
    (rows : Array StoredRow) (r : StoredRow) (h : r ∈ rows.filter (eligible visible ack)) :
    r ∈ rows ∧ visible.contains r.key = false ∧
      (ack.isEmpty = true ∨ ack.contains (Delivery.rowKey r.key) = false) := by
  simpa [eligible] using Array.mem_filter.mp h

structure Hit where
  compound : Nat
  related : Bool
  information : Nat
  offer : Offer

def ahead (x y : Hit) : Bool :=
  if x.compound != y.compound then x.compound > y.compound
  else if x.related != y.related then x.related
  else if x.information != y.information then x.information > y.information
  else beforeOffer x.offer y.offer

/-- Limit work to the cache rows already pinned for the question. Deduplicate
by original file coordinate before computing the frequency of any term. -/
def proposeGaps (packet : DeliveryPacket) (owners : ObservedBlocks.Owners)
    (catalog : Std.HashMap String (Array StoredRow)) (signals : Std.HashMap Address Nat)
    (question : String) (delivered : List String) : Array Offer := Id.run do
  let mut targets : Std.HashMap (String × Synapses.File) Nat := {}
  let mut bindings : Std.HashMap (Synapses.File × Packet.ReadOrigin) Nat := {}
  let mut visible : Std.HashSet Key := {}
  for part in packet.parts, n in [:packet.parts.length] do
    let some shared := part.shared | continue
    for r in shared.rows do
      visible := visible.insert r.key
      for o in r.origins do
        let id := Packet.readOrigin o
        targets := targets.insert (id.1,r.key.file) n
        bindings := bindings.insert (r.key.file,id) n
  if visible.isEmpty then return #[]
  let ack := Std.HashSet.ofList (delivered.filter (·.startsWith "c:"))
  let query := Std.HashSet.ofArray (terms question)
  let mut hints : Std.HashMap Key Hint := {}
  let mut freq : Std.HashMap String Nat := {}
  let mut found : Array (String × Nat × Hint) := #[]
  for owner in catalog.keys.toArray.qsortOrd do
    let rows := catalog.getD owner #[]
    for row in rows, i in [:rows.size] do
      let some origin := row.origins[0]? | continue
      let db := origin.binding.database
      unless targets.contains (db,row.key.file) && owners.contains (db,owner) do continue
      let words ← match hints[row.key]? with
        | some known => pure known.words
        | none => do
          let hits := (symbols row.code).filter query.contains |>.toList.eraseDups.toArray
          for w in hits do freq := freq.insert w (freq.getD w 0 + 1)
          hints := hints.insert row.key ⟨hits,none⟩
          pure hits
      let edge := signals[(db,row.key)]?
      if (edge.isSome || !words.isEmpty) && eligible visible ack row then
        found := found.push (owner,i,⟨words,edge⟩)
  let mut hits : Array Hit := #[]
  let mut seen : Std.HashSet Key := {}
  let strength := fun (h : Hint) => h.words.foldl
    (fun v w => v + w.length * 1024 / (freq.getD w 0+1)) ((h.graph.map (fun p => 1024/(p+1))).getD 0)
  let sorted := found.map fun (o,i,h) => (strength h,o,i)
  for (weight,owner,i) in sorted.qsort (fun (a,x,i) (b,y,j) =>
      if a != b then a > b else if x != y then x < y else i < j) do
    if hits.size >= 128 then break
    let rows := catalog.getD owner #[]
    let some r := rows[i]? | continue
    if seen.contains r.key then continue
    let some origin := r.origins[0]? | continue
    let db := origin.binding.database
    let file := r.key.file
    let context := neighborhood rows i
    let some witness := admittedWitness? owners db file context | continue
    let some dest := targets[(db,file)]? | continue
    let existing := bindings[(file,witness)]?
    let missing := context.filter (eligible visible ack)
    if missing.isEmpty then continue
    let some first := context[0]? | continue
    let some last := context.back? | continue
    let scope := Synapses.Range.mk file first.key.line last.key.line
    let cost := missing.foldl (fun n row => n+(Packet.rowText row).length) 0
    let mut queryWords : Std.HashSet String := {}
    let mut linked := false
    for row in missing do
      if let some h := hints[row.key]? then
        for w in h.words do queryWords := queryWords.insert w
      if signals.contains (db,row.key) then linked := true
    let near := fun n => visible.contains ⟨file,n⟩ || signals.contains (db,⟨file,n⟩)
    let left := (List.range 2).any (fun n => near (first.key.line-1-n))
    let right := (List.range 2).any (fun n => near (last.key.line+1+n))
    let bridge := left || right
    let phrase := queryWords.fold (fun n w => if w.startsWith "+" then max n w.length else n) 0
    hits := hits.push ⟨phrase,linked || bridge,weight + strength ⟨queryWords.toArray,none⟩,
      ⟨existing.getD dest,witness,missing,cost,owner ++ ":" ++ toString i,scope,context,existing.isNone⟩⟩
    for m in missing do seen := seen.insert m.key
  return (hits.qsort ahead).map (·.offer)

def retains (original : Array StoredRow) (index : Std.HashMap Key StoredRow) : Bool :=
  original.all fun r => index[r.key]?.any fun kept =>
    kept.key == r.key && kept.code == r.code && r.origins.all kept.origins.contains

theorem retains_every_origin (original : Array StoredRow) (index : Std.HashMap Key StoredRow)
    (ok : retains original index = true) (r : StoredRow) (member : r ∈ original)
    (o : Origin) (witness : o ∈ r.origins) :
    ∃ kept, index[r.key]? = some kept ∧ kept.key = r.key ∧ kept.code = r.code ∧ o ∈ kept.origins := by
  have present := Array.all_eq_true'.mp ok r member
  cases eq : index[r.key]? with
  | none => simp [eq] at present
  | some kept =>
    simp only [eq, Option.any_some, Bool.and_eq_true, beq_iff_eq] at present
    exact ⟨kept, rfl, present.1.1, present.1.2,
      Array.mem_of_contains_eq_true (Array.all_eq_true'.mp present.2 o witness)⟩

/-- Reuse one read directory per plan. Each plan retains its own receipt
key and only includes rows that were actually present before packing. -/
def consolidate (packet : DeliveryPacket) : DeliveryPacket := Id.run do
  let mut groups : Std.HashMap String (Array StoredRow) := {}
  let mut counts : Std.HashMap String Nat := {}
  for part in packet.parts do
    let some s := part.shared | continue
    if part.context.isSome then return packet
    groups := groups.insert s.plan (groups.getD s.plan #[] ++ s.rows)
    counts := counts.insert s.plan (counts.getD s.plan 0 + 1)
  let mut parts := #[]
  for part in packet.parts do
    let some s := part.shared | parts := parts.push part; continue
    if counts.getD s.plan 0 < 2 then parts := parts.push part; continue
    let some rows := groups[s.plan]? | continue
    groups := groups.erase s.plan
    let .ok merged := Delivery.merge rows | return packet
    unless retains rows (Std.HashMap.ofArray (merged.map (fun r => (r.key,r)))) do return packet
    let shared := {s with rows := merged}
    parts := parts.push {part with shared := some shared, keys := shared.keys, text := shared.render}
  return {packet with parts := parts.toList, joinShared := true, groupReads := true}

/-- Count distinct locations up to ambiguity, independent of how many chats
recorded a row. A name never establishes equality or a completed Work. -/
inductive Sites where
  | empty
  | one (line : Nat)
  | many
  deriving BEq

def Sites.note (s : Sites) (line : Nat) : Sites :=
  match s with
  | .empty => .one line
  | .one n => if n == line then s else .many
  | .many => .many

theorem Sites.repeat_same (s : Sites) (n : Nat) : (s.note n).note n = s.note n := by
  cases s with
  | one m => by_cases eq : m = n <;> simp [Sites.note,eq]
  | _ => simp [Sites.note]

theorem Sites.conflict (m n : Nat) (h : m ≠ n) (rest : List Nat) :
    rest.foldl Sites.note ((Sites.one m).note n) = .many := by
  simp only [Sites.note, beq_iff_eq, h, if_false]
  induction rest with
  | nil => rfl
  | cons _ _ ih => exact ih

abbrev Reference := String × Synapses.File × String

/-- A short typed directory avoids repeating JSON field names. Keep the
original canonical coordinates, status frames, and receipt keys intact. -/
def positionRow (g : Delivery.Locations.Group) : Option Json := do
  let .file f := g.subject | none
  return .arr #[toJson f.relative,toJson f.bytes,toJson f.fingerprint,toJson g.ranges]

def readPosition (j : Json) : Option Delivery.Locations.Group := do
  let .arr #[path,size,digest,ranges] := j | none
  let f : Synapses.File := ⟨← (fromJson? path).toOption,← (fromJson? digest).toOption,
    ← (fromJson? size).toOption⟩
  return ⟨.file f,← (fromJson? ranges).toOption⟩

def packPositions (frame : DeliveryFrame) : DeliveryFrame := Id.run do
  let positions := frame.canonicalPositions
  if positions.isEmpty then return frame
  let prior := Delivery.renderLocators positions true
  let some leading := frame.text.dropSuffix? prior | return frame
  let groups := Delivery.Locations.pack positions.toList
  let some encoded := groups.mapM positionRow | return frame
  let lines := encoded.map Json.compress
  let some decoded := lines.mapM (fun s => (Json.parse s).toOption.bind readPosition) | return frame
  unless Delivery.Locations.expand decoded == positions.toList do return frame
  let next := "\nSAVED SOURCE POSITIONS (locations only; path, bytes, BLAKE3, inclusive line ranges)\n" ++
    "\n".intercalate lines ++ "\nEND SAVED SOURCE POSITIONS\n"
  if next.utf8ByteSize ≥ prior.utf8ByteSize || next.length ≥ prior.length then return frame
  return {frame with text := leading.toString ++ next}

def mentions (s : String) : List String :=
  s.splitToList (fun c => !QueryLiterals.nameChar c && c != '-')
    |>.filter fun w => w.length ≥ 3 && (IdentifierParts.parts (fun _ => false) w).length > 1

/-- A mention alone is not an entry. Its next recorded row must supply
subordinate content. This makes no assumption about a closing delimiter. -/
def opensEntry (row next : StoredRow) : Bool :=
  row.key.file == next.key.file && next.key.line == row.key.line+1 &&
    !next.code.trimAscii.isEmpty && Records.indentation row.code < Records.indentation next.code

theorem opensEntry_adjacent {row next : StoredRow} (h : opensEntry row next = true) :
    row.key.file = next.key.file ∧ next.key.line = row.key.line+1 := by
  simp only [opensEntry, Bool.and_eq_true, beq_iff_eq] at h
  exact h.1.1

/-- Raw presentation may escape the very same row. Compare the original
owner and scalar offsets, never text copied from the rendered prompt. -/
def coveredBy (fragments : Array ObservedBlocks.Fragment) (row : StoredRow) : Bool :=
  row.origins.any fun o => fragments.any fun f => f.owner == o.binding.owner &&
    f.first ≤ o.binding.first && o.binding.limit ≤ f.limit

/-- Follow a reference through the same recorded indentation scope. A
paragraph gets its own support from the query and the opening, or an
original graph hint. Keep the condition and its subordinate lines together.
Stop at gaps and peers, never opening another observation. -/
def consequences (rows : Array StoredRow) (i : Nat) (entry : Array StoredRow)
    (witness : Packet.ReadOrigin) (query : Std.HashSet String)
    (signals : Std.HashMap Address Nat) : Array StoredRow := Id.run do
  let some pivot := rows[i]? | return #[]
  let some last := entry.back? | return #[]
  let start := i + (last.key.line - pivot.key.line) + 1
  let some sep := rows[start]? | return #[]
  unless sep.code.trimAscii.isEmpty do return #[]
  let shared := Std.HashSet.ofArray (entry.flatMap fun r => (symbols r.code).filter query.contains)
  let depth := Records.indentation pivot.code
  let mut group : Array StoredRow := #[]
  let mut linked := false
  let mut nested := false
  for j in [start:min rows.size (i+128)] do
    let some line := rows[j]? | break
    unless line.key.file == pivot.key.file && line.key.line == pivot.key.line + (j-i) &&
        inRead witness #[line] do break
    if line.code.trimAscii.isEmpty then
      if nested && linked then return group
      group := #[]
      linked := false
      nested := false
      continue
    let indent := Records.indentation line.code
    if indent ≤ depth then
      if nested && linked then return group
      break
    if let some prev := group.back? then
      nested := nested || Records.indentation prev.code < indent
    linked := linked || signals.contains (witness.1,line.key) || (symbols line.code).any shared.contains
    group := group.push line
  -- Truncation is not a paragraph boundary.
  return #[]

def printable (visible : Std.HashSet Key) (ack : Std.HashSet String)
    (fragments : Array ObservedBlocks.Fragment) (rows : Array StoredRow) :=
  rows.filter fun row => eligible visible ack row && !coveredBy fragments row

theorem printable_original (visible : Std.HashSet Key) (ack : Std.HashSet String)
    (fragments : Array ObservedBlocks.Fragment) (rows : Array StoredRow) (w : Packet.ReadOrigin)
    (proof : inRead w rows = true) (r : StoredRow) (h : r ∈ printable visible ack fragments rows) :
    r.origins.any (fun o => Packet.readOrigin o == w) = true ∧
    eligible visible ack r = true ∧ coveredBy fragments r = false := by
  have m := Array.mem_filter.mp h
  exact ⟨inRead_identifies_original w rows proof r m.1, by simpa using m.2⟩

/-- The visible reference and the excerpt must have the same DB and
fingerprinted file. Do not assume an incomplete read is a definition.
The visible packet is already selected, so a new offer cannot displace it. -/
def continuations (packet : DeliveryPacket) (owners : ObservedBlocks.Owners)
    (catalog : Std.HashMap String (Array StoredRow)) (signals : Std.HashMap Address Nat)
    (question : String) (delivered : List String) : Array Offer := Id.run do
  let mut shown : Std.HashMap Reference Sites := {}
  let mut visible : Std.HashSet Key := {}
  let mut dest : Std.HashMap (Synapses.File × Packet.ReadOrigin) Nat := {}
  for (part,index) in packet.parts.toArray.zipIdx do
    let some shared := part.shared | continue
    for row in shared.rows do
      visible := visible.insert row.key
      let ids := mentions row.code
      for origin in row.origins do
        let b := origin.binding
        unless owners[(b.database,b.owner)]?.any (fun o => o.work == b.work && o.files.contains row.key.file) do continue
        dest := dest.insert (row.key.file,Packet.readOrigin origin) index
        for id in ids do
          let key := (b.database,row.key.file,id)
          shown := shown.insert key ((shown.getD key .empty).note row.key.line)
  if dest.isEmpty then return #[]
  let mut other : Std.HashMap Reference Sites := {}
  let mut choices := #[]
  for owner in catalog.keys.toArray.qsortOrd do
    let rows := catalog.getD owner #[]
    for row in rows, i in [:rows.size] do
      if visible.contains row.key then continue
      let some origin := row.origins[0]? | continue
      let b := origin.binding
      unless b.owner == owner && owners[(b.database,owner)]?.any
          (fun o => o.work == b.work && o.files.contains row.key.file) do continue
      -- A hidden duplicate counts against uniqueness even when already
      -- acknowledged. Only an existing read frame can fund an addition.
      for id in row.code.splitToList (fun c => !QueryLiterals.nameChar c && c != '-') do
        if id.length < 3 then continue
        let key := (b.database,row.key.file,id)
        unless shown.getD key .empty == .many do continue
        other := other.insert key ((other.getD key .empty).note row.key.line)
        choices := choices.push (key,owner,i)
  let ack := Std.HashSet.ofList (delivered.filter (·.startsWith "c:"))
  let query := Std.HashSet.ofArray (terms question)
  let fragments := packet.observedFragments
  let mut offers : Array (Offer × Option Offer) := #[]
  let mut seen : Std.HashSet Address := {}
  for (key,owner,i) in choices do
    let (db,file,name) := key
    let rows := catalog.getD owner #[]
    let some r := rows[i]? | continue
    unless other.getD key .empty == .one r.key.line && eligible visible ack r do continue
    if seen.contains (db,r.key) then continue
    let some child := rows[i+1]? | continue
    unless opensEntry r child && eligible visible ack child &&
        !coveredBy fragments r && !coveredBy fragments child do continue
    let block := neighborhood rows i
    let some witness := admittedWitness? owners db file block | continue
    let some index := dest[(file,witness)]? | continue
    let some first := block[0]? | continue
    let some last := block.back? | continue
    -- Require an entry, not an arbitrary mention in the middle of a body.
    unless (block.findSome? fun line => (mentions line.code).head?.map (line.key,·)) ==
        some (r.key,name) do continue
    let missing := printable visible ack fragments block
    unless missing.any (fun line => signals.contains (db,line.key) ||
      (symbols line.code).any query.contains) do continue
    seen := seen.insert (db,r.key)
    let scope := Synapses.Range.mk file first.key.line last.key.line
    let cost := missing.foldl (fun n line => n+(Packet.rowText line).length) 0
    let core : Offer := ⟨index,witness,missing,cost,owner ++ ":" ++ toString i,scope,block,false⟩
    let extra := consequences rows i block witness query signals
    let more := printable visible ack fragments extra
    let extension : Option Offer := do
      let endRow ← more.back?
      guard (inRead witness (block ++ extra))
      let charge := more.foldl (fun n line => n+(Packet.rowText line).length) cost
      return {core with
        rows := missing ++ more, chars := charge,
        scope := Synapses.Range.mk file first.key.line endRow.key.line, context := block ++ extra}
    offers := offers.push (core,extension)
    if offers.size == 128 then break
  -- Fund the supported entries first. An extension contains its core,
  -- so the normal distinct-row charge only spends the remaining budget.
  let ordered := offers.qsort (fun a b => beforeOffer a.1 b.1)
  return ordered.map Prod.fst ++ ordered.filterMap Prod.snd

def completeReferences (source : IndexedContext) (base : Handoff)
    (owners : ObservedBlocks.Owners) (catalog : Std.HashMap String (Array StoredRow))
    (signals : Std.HashMap Address Nat) (question : String) (delivered : List String)
    (chars bytes : Nat) : IO Handoff := do
  let some ready := base.advisoryPacket? | return base
  let start ← IO.monoMsNow
  if source.hookDeadline.any (· < start+2000) then return base
  let packet := ready.val
  let offers := continuations packet owners catalog signals question delivered
  if offers.isEmpty then return base
  let compact := {packet with frames := packet.frames.map packPositions}
  -- The primary selector already published its own receipt. Its completion
  -- status and owner accounting must not be overwritten by this optional pass.
  let out ← fit {source with receipt := none} base compact owners delivered chars bytes offers 0 {}
  let some result := out.packet | return base
  if out.text == base.text then return base
  let prior := packet.sharedRows
  let rows := result.sharedRows
  unless rows.size > prior.size && retains prior (Std.HashMap.ofArray (rows.map fun r => (r.key,r))) do
    return base
  Receipt.observe source.receipt "reference-completion" (Json.mkObj [
    ("offers",toJson offers.size),("added",toJson (rows.size-prior.size)),
    ("elapsedMs",toJson ((← IO.monoMsNow)-start))])
  return out

def supplement (source : IndexedContext) (base : Handoff) (plan : Transport.Plan)
    (owners : ObservedBlocks.Owners) (catalog : Std.HashMap String (Array StoredRow))
    (question : String) (delivered : List String) (chars bytes : Nat) : IO Handoff := do
  let some ready := base.advisoryPacket? | return base
  let start ← IO.monoMsNow
  if catalog.isEmpty || ready.val.parts.all (·.shared.isNone) ||
      (source.hookDeadline.any (· < start+2000)) then return base
  -- Optional completion must not make latency depend on the size of the
  -- project. Never read another owner, or scan beyond a bounded hot set.
  let limits : Recommend.Limits := {}
  let mut count := 0
  let mut input := question.utf8ByteSize
  for (_,rows) in catalog do
    count := count + rows.size
    if count > 4 * limits.facts then return base
    for row in rows do
      input := input + row.code.utf8ByteSize
      if input > limits.bytes then return base
  let signals := anchors source.synaptic plan
  let packet := consolidate ready.val
  let offers := proposeGaps packet owners catalog signals question delivered
  let out ← fit source base packet owners delivered chars bytes offers signals.size {complete := plan.complete}
  Receipt.observe source.receipt "file-completion" (Json.mkObj [
    ("signals",toJson signals.size),("proposals",toJson offers.size),
    ("included",toJson (out.text != base.text)),("elapsedMs",toJson ((← IO.monoMsNow)-start))])
  completeReferences source out owners catalog signals question delivered chars bytes

end Eggshell.Plugin.EvidenceGaps
