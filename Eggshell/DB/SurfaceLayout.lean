module

public import Eggshell.DB.MemoryIndex
public import Eggshell.DB.Windows
public import Eggshell.DB.Wire
public import Eggshell.LogicalText

@[expose] public section
namespace Eggshell.DB.SurfaceLayout
open Lean Storage MemoryIndex

/-- Coordinates and immutable term references replace resident logical text.
The original and normalized byte ranges remain separate. -/
structure Unit where
  term : ObjectRef
  ordinal : Nat
  logicalStart : Nat
  logicalStop : Nat
  sourceStart : Nat
  sourceStop : Nat
  deriving ToJson, FromJson, BEq

/-- Counts already persisted by logical.layout.v1. Decoding this completion
record is required before trusting occurrence coordinates. -/
structure Summary where
  count : Nat
  bytes : Nat

def Summary.encode (summary : Summary) : Object :=
  .record (toJson ("eggshell.logical.layout.v1", summary.count, summary.bytes)).compress []

def Summary.decode (object : Object) : Except String Summary := do
  let .record metadata [] := object | throw "invalid logical layout object"
  let (format, count, bytes) : String × Nat × Nat ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.logical.layout.v1" do throw "invalid logical layout format"
  pure ⟨count, bytes⟩

def Unit.within (unit : Unit) (summary : Summary) (sourceBytes : Nat) : Bool :=
  unit.ordinal < summary.count && unit.logicalStop ≤ summary.bytes && unit.sourceStop ≤ sourceBytes

theorem Unit.within_bounds (unit : Unit) (summary : Summary) (sourceBytes : Nat)
    (accepted : unit.within summary sourceBytes = true) :
    unit.ordinal < summary.count ∧ unit.logicalStop ≤ summary.bytes ∧ unit.sourceStop ≤ sourceBytes := by
  simpa [within, and_assoc] using accepted

def Unit.encode (unit : Unit) : Object :=
  .record (toJson ("eggshell.logical.unit.v1", unit)).compress [unit.term]

def Unit.decode (object : Object) : Except String Unit := do
  let .record metadata dependencies := object | throw "invalid logical unit"
  let (format, unit) : String × Unit ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.logical.unit.v1" && dependencies == [unit.term] &&
      unit.logicalStart < unit.logicalStop && unit.sourceStart < unit.sourceStop &&
      unit.logicalStop - unit.logicalStart == unit.term.bytes do
    throw "invalid logical unit coordinates or dependencies"
  pure unit

structure Anchor where
  first : Nat
  last : Nat
  logicalStart : Nat
  logicalStop : Nat
  sourceStart : Nat
  sourceStop : Nat
  deriving ToJson, FromJson, BEq, DecidableEq

def Anchor.valid (anchor : Anchor) : Bool :=
  anchor.first < anchor.last && anchor.last - anchor.first ≤ 3 &&
    anchor.logicalStart < anchor.logicalStop && anchor.sourceStart < anchor.sourceStop

def Anchor.codec : Wire.Codec Anchor :=
  (Wire.natural.product (Wire.natural.product (Wire.natural.product
    (Wire.natural.product (Wire.natural.product Wire.natural))))).iso
    (fun anchor => (anchor.first, anchor.last, anchor.logicalStart,
      anchor.logicalStop, anchor.sourceStart, anchor.sourceStop))
    (fun (first, last, logicalStart, logicalStop, sourceStart, sourceStop) =>
      ⟨first, last, logicalStart, logicalStop, sourceStart, sourceStop⟩)
    (by intro anchor; cases anchor; rfl)

def Anchor.single (unit : Unit) : Anchor :=
  ⟨unit.ordinal, unit.ordinal + 1, unit.logicalStart, unit.logicalStop,
    unit.sourceStart, unit.sourceStop⟩

def Anchor.logicalUnit (anchor : Anchor) (text : String) : LogicalText.Unit :=
  ⟨⟨anchor.logicalStart, anchor.logicalStop⟩,
    ⟨anchor.sourceStart, anchor.sourceStop⟩, text⟩

/-- A width-one anchor contains exactly the coordinates formerly duplicated
in the per-token unit table. Context lookup can therefore reconstruct the
same logical unit without a second persistent index. -/
theorem Anchor.single_logicalUnit (unit : Unit) (text : String) :
    (Anchor.single unit).logicalUnit text =
      ⟨⟨unit.logicalStart, unit.logicalStop⟩,
        ⟨unit.sourceStart, unit.sourceStop⟩, text⟩ := rfl

/-- A bounded block owns inline occurrence coordinates. Only its continuation
is an object dependency; appending a block never copies older coordinates. -/
structure Link where
  anchor : Anchor
  next : Option ObjectRef
  following : List Anchor := []
  deriving BEq, DecidableEq

def Link.tag : List Char := "eggshell.anchor.v3:".toList

def Link.anchors (link : Link) : List Anchor := link.anchor :: link.following

def Link.valid (link : Link) : Bool :=
  link.anchors.all Anchor.valid && link.following.length < 32

def Link.codec := Anchor.codec.product (Wire.list Anchor.codec)

def Link.encode (link : Link) : Object :=
  .record (String.ofList (tag ++ Wire.hexChars (Link.codec.encode (link.anchor, link.following)))) link.next.toList

def Link.decode (object : Object) : Except String Link := do
  let .record metadata dependencies := object | throw "invalid anchor occurrence object"
  unless metadata.toList.take tag.length == tag do throw "invalid anchor occurrence format"
  let next ← match dependencies with
    | [] => pure none
    | [ref] => pure (some ref)
    | _ => throw "invalid anchor occurrence dependencies"
  let bytes ← Wire.unhex (metadata.toList.drop tag.length) []
  let ((anchor, following), rest) ← Link.codec.decode bytes
  let link : Link := ⟨anchor, next, following⟩
  unless rest.isEmpty && link.valid do throw "invalid anchor occurrence coordinates or block length"
  pure link

theorem link_roundtrip (link : Link) (valid : link.valid = true) :
    Link.decode link.encode = .ok link := by
  have decoded := Link.codec.roundtrip (link.anchor, link.following) []
  simp only [List.append_nil] at decoded
  rcases link with ⟨anchor, next, following⟩
  cases next <;>
    simp [Link.decode, Link.encode, String.toList_ofList,
      Wire.unhex_exact, decoded, valid, bind, Except.bind, pure, Except.pure]

abbrev AnchorCursor := List (ObjectRef × Nat)

/-- The offset is part of the continuation: stopping midway through a block
does not reread its earlier occurrences or omit later widths. -/
def Link.step (link : Link) (ref : ObjectRef) (offset : Nat) (rest : AnchorCursor) :
    Except String (Anchor × AnchorCursor) :=
  match link.anchors.drop offset with
  | [] => .error "anchor block cursor is outside its page"
  | anchor :: tail => .ok (anchor,
      if tail.isEmpty then link.next.toList.map (·, 0) ++ rest else (ref, offset + 1) :: rest)

theorem link_step_exact (link : Link) (ref : ObjectRef) (offset : Nat) (rest : AnchorCursor)
    (valid : link.valid = true) :
    (Link.decode link.encode).bind (fun decoded => decoded.step ref offset rest) =
      link.step ref offset rest := by
  rw [link_roundtrip link valid]; rfl

def anchorContents (contents : ObjectRef → List Anchor) (cursor : AnchorCursor) : List Anchor :=
  cursor.flatMap fun (ref, offset) => (contents ref).drop offset

/-- The concrete cursor transition preserves the remaining sequence, also
when a quota cuts a block in the middle. Only the decoded page equation is
assumed; offset arithmetic and the next-width boundary are proved here. -/
theorem Link.step_preserves (link : Link) (ref : ObjectRef) (offset : Nat)
    (rest next : AnchorCursor) (anchor : Anchor) (contents : ObjectRef → List Anchor)
    (decoded : contents ref = link.anchors ++ link.next.toList.flatMap contents)
    (accepted : link.step ref offset rest = .ok (anchor, next)) :
    anchorContents contents ((ref, offset) :: rest) = anchor :: anchorContents contents next := by
  unfold Link.step at accepted
  cases found : link.anchors.drop offset with
  | nil => simp [found] at accepted
  | cons first tail =>
    have within : offset < link.anchors.length := by
      have len := congrArg List.length found
      simp only [List.length_drop, List.length_cons] at len
      omega
    have after : link.anchors.drop (offset + 1) = tail := by
      rw [List.drop_add_one_eq_tail_drop, found]
      rfl
    simp only [found] at accepted
    cases tail with
    | nil =>
      simp only [List.isEmpty_nil, ↓reduceIte, Except.ok.injEq, Prod.mk.injEq] at accepted
      obtain ⟨rfl, rfl⟩ := accepted
      simp [anchorContents, decoded, List.drop_append_of_le_length (Nat.le_of_lt within),
        found, List.flatMap_append, List.flatMap_map]
    | cons second tail =>
      simp only [List.isEmpty_cons, Bool.false_eq_true, ↓reduceIte,
        Except.ok.injEq, Prod.mk.injEq] at accepted
      obtain ⟨rfl, rfl⟩ := accepted
      have further : offset + 1 ≤ link.anchors.length := by omega
      simp [anchorContents, decoded, List.drop_append_of_le_length (Nat.le_of_lt within),
        List.drop_append_of_le_length further, found, after, List.append_assoc]

theorem link_dependencies (link : Link) :
    ∃ metadata, link.encode = .record metadata link.next.toList ∧ link.next.toList.length ≤ 1 := by
  refine ⟨_, rfl, ?_⟩
  cases link.next <;> simp

theorem link_height_decreases (link : Link) (next : ObjectRef) (present : link.next = some next) :
    next.height < link.encode.reference.height := by
  apply record_height_decreases
  simp [present]

/-- The fixed-width radix address is only a route.  The complete logical lane
and width travel with the value and are verified before its head can be used. -/
structure HeadEntry where
  lane : String
  width : Nat
  head : ObjectRef

def HeadEntry.encode (entry : HeadEntry) : Object :=
  .record (toJson ("eggshell.surface-anchor-head.v4", entry.lane, entry.width)).compress [entry.head]

def HeadEntry.decode (object : Object) : Except String HeadEntry := do
  let .record metadata [head] := object | throw "invalid surface anchor head"
  let (format, lane, width) : String × String × Nat ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.surface-anchor-head.v4" do
    throw "invalid surface anchor head format"
  pure ⟨lane, width, head⟩

def HeadEntry.accepts (entry : HeadEntry) (lane : String) (width : Nat) : Bool :=
  entry.lane == lane && entry.width == width

theorem HeadEntry.accepts_exact (entry : HeadEntry) (lane : String) (width : Nat)
    (accepted : entry.accepts lane width = true) :
    entry.lane = lane ∧ entry.width = width := by
  simpa [HeadEntry.accepts] using accepted

def readHeadEntry (store : ObjectStore) (ref : ObjectRef) (lane : String) (width : Nat) :
    IO ObjectRef := do
  let entry ← IO.ofExcept (HeadEntry.decode (← store.get ref))
  unless entry.accepts lane width do
    throw (IO.userError "surface anchor head routing collision")
  pure entry.head

def pendingHead (tx : Transaction) (lane : String) (width : Nat) : IO (Option ObjectRef) := do
  let some ref ← tx.nestedGet (tableKey anchorHeadsTable) (anchorHeadAddress lane width) |
    return none
  return some (← readHeadEntry tx.base.db.objects.store ref lane width)

def storedHead (store : ObjectStore) (root : Option TableRoot) (lane : String) (width : Nat) :
    IO (Option ObjectRef) := do
  let some ref ← TableRoot.get store root (anchorHeadAddress lane width) | return none
  return some (← readHeadEntry store ref lane width)

/-- One immutable head per width preserves the existing matcher's order:
widths 1,2,3, and latest occurrence first within each width. -/

def appendAnchor (tx : Transaction) (table : String) (anchor : Anchor) : IO Transaction := do
  unless anchor.valid do throw (IO.userError "invalid anchor occurrence coordinates")
  let width := anchor.last - anchor.first
  let previous ← pendingHead tx table width
  let link : Link := ⟨anchor, previous, []⟩
  let next ← tx.base.db.objects.store.put link.encode
  let entry ← tx.base.db.objects.store.put (HeadEntry.encode ⟨table, width, next⟩)
  tx.nestedSet (tableKey anchorHeadsTable) (anchorHeadAddress table width) (some entry)

def batchRows (events : List (String × Anchor)) (key : String × Nat) : List Anchor :=
  ((events.map fun (table, anchor) => ((table, anchor.last - anchor.first), anchor)).filterMap
    fun event => if event.1 == key then some event.2 else none).reverse

theorem anchor_block_partition (anchors : List Anchor) :
    anchors.take 32 ++ anchors.drop 32 = anchors :=
  List.take_append_drop 32 anchors

theorem anchor_block_bounded (anchors : List Anchor) :
    (anchors.take 32).length ≤ 32 :=
  List.length_take_le 32 anchors

def writeAnchorBlocks (store : ObjectStore) (anchors : List Anchor)
    (previous : Option ObjectRef) : IO (Option ObjectRef) :=
  match anchors with
  | [] => pure previous
  | anchor :: rest => do
      let block := anchor :: rest
      let older ← writeAnchorBlocks store (block.drop 32) previous
      let first :: following := block.take 32 |
        throw (IO.userError "nonempty anchor block lost its first occurrence")
      let link : Link := ⟨first, older, following⟩
      unless link.valid do throw (IO.userError "invalid bounded anchor block")
      return some (← store.put link.encode)
termination_by anchors.length
decreasing_by
  simp only [List.length_drop, List.length_cons]
  omega

/-- Events arrive oldest first, while occurrence queries consume newest first.
One bounded source-page slice is grouped by exact lane and width. A group may
span several immutable blocks; the older block is written first and the final
head therefore exposes precisely newest-first occurrence order. -/
def appendAnchors (tx : Transaction) (events : List (String × Anchor)) : IO Transaction := do
  unless events.length ≤ 256 do throw (IO.userError "anchor write batch exceeds its allowance")
  for (table, anchor) in events do
    unless anchor.valid && table.utf8ByteSize ≤ 4096 do
      throw (IO.userError "invalid anchor occurrence coordinates or table name")
  let tagged := events.map fun (table, anchor) => ((table, anchor.last - anchor.first), anchor)
  let keys := (tagged.map (·.1)).eraseDups
  let mut updates : List (Radix.Key × Option ObjectRef) := []
  for key in keys do
    let anchors := batchRows events key
    let previous ← pendingHead tx key.1 key.2
    let some next ← writeAnchorBlocks tx.base.db.objects.store anchors previous |
      throw (IO.userError "empty anchor write group")
    let entry ← tx.base.db.objects.store.put (HeadEntry.encode ⟨key.1, key.2, next⟩)
    updates := (anchorHeadAddress key.1 key.2, some entry) :: updates
  let orderedUpdates := updates.reverse
  let mut next := tx
  for offset in [:((orderedUpdates.length + 31) / 32)] do
    let rows := (orderedUpdates.drop (offset * 32)).take 32
    next ← next.nestedSetBatch (tableKey anchorHeadsTable) rows (by
      exact Nat.le_trans (List.length_take_le 32 _) (Nat.le_refl 32))
  pure next

def retainMatching [BEq κ] (key : κ) (items : List α) (item : κ × α) : List α :=
  if item.1 == key then item.2 :: items else items

/-- This is the order of the old surfaceIndex's prepend fold, not a sorted
approximation. Each key's persistent head implements the same transition. -/
theorem occurrence_order [BEq κ] (key : κ) (events : List (κ × α)) (old : List α) :
    events.foldl (retainMatching key) old =
      (events.filterMap (fun event => if event.1 == key then some event.2 else none)).reverse ++ old := by
  induction events generalizing old with
  | nil => rfl
  | cons event rest ih =>
    simp only [List.foldl_cons, ih, List.filterMap_cons]
    by_cases same : event.1 == key <;> simp [same, retainMatching, List.reverse_cons, List.append_assoc]

/-- Exactly the order of the former per-occurrence prepend operations, for
every table and width, including a group absent from this batch. -/
theorem batchRows_exact (events : List (String × Anchor)) (key : String × Nat) (old : List Anchor) :
    batchRows events key ++ old =
      (events.map fun (table, anchor) => ((table, anchor.last - anchor.first), anchor)).foldl
        (retainMatching key) old := (occurrence_order _ _ _).symm

theorem batchRows_bounded (events : List (String × Anchor)) (key : String × Nat)
    (bounded : events.length ≤ 32) : (batchRows events key).length ≤ 32 := by
  unfold batchRows
  rw [List.length_reverse]
  exact Nat.le_trans (List.length_filterMap_le _ _) (by simpa using bounded)

structure PendingAnchors where
  events : List (String × Anchor) := []
  bounded : events.length ≤ 256 := by simp

def PendingAnchors.push (pending : PendingAnchors) (table : String) (anchor : Anchor)
    (room : pending.events.length < 256) : PendingAnchors :=
  ⟨(table, anchor) :: pending.events, by simp only [List.length_cons]; omega⟩

theorem pending_bounded (pending : PendingAnchors) : pending.events.length ≤ 256 := pending.bounded

structure AnchorPage (budget : Nat) where
  anchors : Array Anchor
  bounded : anchors.size ≤ budget
  next : AnchorCursor

def AnchorPage.advance (page : AnchorPage budget) (room : page.anchors.size < budget)
    (anchor : Anchor) (next : AnchorCursor) : AnchorPage budget :=
  ⟨page.anchors.push anchor, by simp only [Array.size_push]; omega, next⟩

/-- The executable page step preserves the complete remaining sequence,
including later widths. The premise gives the content of the one fetched link. -/
theorem AnchorPage.advance_exact (page : AnchorPage budget) (room : page.anchors.size < budget)
    (anchor : Anchor) (next : AnchorCursor) (contents : AnchorCursor → List Anchor)
    (decoded : contents page.next = anchor :: contents next) :
    (page.advance room anchor next).anchors.toList ++ contents (page.advance room anchor next).next =
      page.anchors.toList ++ contents page.next := by
  simp [advance, decoded, List.append_assoc]

theorem AnchorPage.advance_link_exact (page : AnchorPage budget) (room : page.anchors.size < budget)
    (link : Link) (ref : ObjectRef) (offset : Nat) (rest next : AnchorCursor) (anchor : Anchor)
    (contents : ObjectRef → List Anchor) (cursor : page.next = (ref, offset) :: rest)
    (decoded : contents ref = link.anchors ++ link.next.toList.flatMap contents)
    (accepted : link.step ref offset rest = .ok (anchor, next)) :
    (page.advance room anchor next).anchors.toList ++
      anchorContents contents (page.advance room anchor next).next =
      page.anchors.toList ++ anchorContents contents page.next := by
  apply AnchorPage.advance_exact
  rw [cursor]
  exact link.step_preserves ref offset rest next anchor contents decoded accepted

def anchorCursor (snapshot : Snapshot) (owner : ObjectRef) (field : Field)
    (surface : ObjectRef) : IO AnchorCursor := do
  let mut heads : AnchorCursor := []
  let lane := anchorsTable owner field surface
  let root ← snapshot.tableRoot anchorHeadsTable
  for width in [1, 2, 3] do
    if let some head ← storedHead snapshot.db.objects.store root lane width then
      heads := (head, 0) :: heads
  pure heads.reverse

/-- Advance without loading later occurrences. A page boundary retains the
exact continuation; the consumer decides how much evidence its query needs. -/
def readAnchors (store : ObjectStore) (cursor : AnchorCursor) (budget : Nat := 64) :
    IO (AnchorPage budget) := do
  unless 0 < budget && budget ≤ 256 do throw (IO.userError "invalid anchor page budget")
  let mut result : AnchorPage budget := ⟨#[], by simp, cursor⟩
  for _ in [:budget] do
    let (head, offset) :: rest := result.next | break
    let link ← IO.ofExcept (Link.decode (← store.get head))
    let (anchor, next) ← IO.ofExcept (link.step head offset rest)
    if room : result.anchors.size < budget then
      result := result.advance room anchor next
    else break
  pure result

structure State where
  count : Nat := 0
  bytes : Nat := 0
  window : Windows.State Unit := {}

def place (state : State) (term : ObjectRef) (start stop : Nat) (separated : Bool) : Unit :=
  let beginning := state.bytes + if separated && state.count > 0 then 1 else 0
  ⟨term, state.count, beginning, beginning + term.bytes, start, stop⟩

def advance (state : State) (unit : Unit) : State :=
  ⟨state.count + 1, unit.logicalStop, Windows.push state.window unit⟩

theorem place_length (state : State) (term : ObjectRef) (start stop : Nat) (separated : Bool) :
    (place state term start stop separated).logicalStop -
      (place state term start stop separated).logicalStart = term.bytes := by
  simp [place]

theorem place_source (state : State) (term : ObjectRef) (start stop : Nat) (separated : Bool) :
    (place state term start stop separated).sourceStart = start ∧
      (place state term start stop separated).sourceStop = stop := ⟨rfl, rfl⟩

theorem advance_window (state : State) (seen : List Unit)
    (accurate : state.window.recent = seen.reverse.take 2) (unit : Unit) :
    (advance state unit).window.recent = (seen ++ [unit]).reverse.take 2 :=
  Windows.push_exact state.window seen accurate unit

abbrev SurfaceKey := List (ObjectRef × Bool)

def surfaceKey : List Unit → SurfaceKey
  | [] => []
  | first :: rest =>
      (first.term, false) :: (go first rest)
where
  go : Unit → List Unit → SurfaceKey
    | _, [] => []
    | previous, unit :: rest =>
        (unit.term, previous.logicalStop < unit.logicalStart) :: go unit rest

structure SurfaceCache where
  entries : List (SurfaceKey × ObjectRef) := []
  bounded : entries.length ≤ 64 := by simp

def SurfaceCache.lookup (cache : SurfaceCache) (key : SurfaceKey) : Option ObjectRef :=
  (cache.entries.find? (fun entry => decide (entry.1 = key))).map (·.2)

theorem SurfaceCache.lookup_exact (cache : SurfaceCache) (key : SurfaceKey)
    (ref : ObjectRef) (found : cache.lookup key = some ref) :
    (key, ref) ∈ cache.entries := by
  unfold lookup at found
  cases selected : cache.entries.find? (fun entry => decide (entry.1 = key)) with
  | none => simp [selected] at found
  | some entry =>
      have present := List.mem_of_find?_eq_some selected
      have same := List.find?_some selected
      have keyEq := of_decide_eq_true same
      simp only [selected, Option.map_some, Option.some.injEq] at found
      subst ref
      exact keyEq ▸ present

def SurfaceCache.remember (cache : SurfaceCache) (key : SurfaceKey) (ref : ObjectRef) : SurfaceCache :=
  let entries := ((key, ref) :: cache.entries.filter (fun entry => decide (entry.1 != key))).take 64
  ⟨entries, by simp [entries]; omega⟩

theorem SurfaceCache.remember_bounded (cache : SurfaceCache) (key : SurfaceKey) (ref : ObjectRef) :
    (cache.remember key ref).entries.length ≤ 64 := (cache.remember key ref).bounded

/-- Read each of at most three term streams, inserting only the separator
bytes recorded by normalization. The page-local cache is keyed by every term
reference and separator bit that determines the result. Its fixed 64-entry
bound covers the live three-token windows without growing with the corpus. -/
def surfaceObject (store : ObjectStore) (space : ObjectRef)
    (cache : IO.Ref SurfaceCache) (units : List Unit) : IO ObjectRef := do
  unless !units.isEmpty && units.length ≤ 3 do throw (IO.userError "invalid anchor window")
  let key := surfaceKey units
  if let some ref := (← cache.get).lookup key then return ref
  let mut previous : Option Unit := none
  let mut slices : List Slice := []
  for unit in units do
    if let some earlier := previous then
      unless earlier.logicalStop ≤ unit.logicalStart && unit.logicalStart ≤ earlier.logicalStop + 1 do
        throw (IO.userError "noncontiguous logical anchor")
      if earlier.logicalStop < unit.logicalStart then slices := ⟨space, 0, 1⟩ :: slices
    slices := ⟨unit.term, 0, unit.term.bytes⟩ :: slices
    previous := some unit
  let cursor ← IO.mkRef ({todo := slices.reverse} : RangeCursor)
  let ref ← store.ingestFrom fun requested => do
    repeat
      let page ← store.readPage (← cursor.get) requested.toNat
      cursor.set page.next
      if !page.data.isEmpty || page.complete then return page.data
  cache.modify (·.remember key ref)
  pure ref

def observe (builder : Builder) (field : Field) (state : State)
    (term : ObjectRef) (start stop : Nat) (separated : Bool)
    (space : ObjectRef) (cache : IO.Ref SurfaceCache)
    (append : Transaction → String → Anchor → IO Transaction := appendAnchor) : IO (Builder × State) := do
  let store := builder.tx.base.db.objects.store
  let unit := place state term start stop separated
  let mut tx := builder.tx
  for window in Windows.emit state.window unit do
    let some first := window.head? | throw (IO.userError "empty emitted anchor")
    let some last := window.getLast? | throw (IO.userError "empty emitted anchor")
    let surface ← surfaceObject store space cache window
    let anchor : Anchor := ⟨first.ordinal, last.ordinal + 1,
      first.logicalStart, last.logicalStop, first.sourceStart, last.sourceStop⟩
    tx ← append tx (anchorsTable builder.owner field surface) anchor
    let ownerTable := ownerSurfacesTable builder.owner field
    if (← tx.tableGet ownerTable surface.id).isNone then
      tx ← ShardedOrdered.set tx (surfacePostingTable builder.source field surface) builder.ordinal (some builder.owner)
      if field == .work then
        tx ← ShardedOrdered.set tx (workSurfaceTable surface) builder.ordinal (some builder.owner)
      tx ← tx.tableSet ownerTable surface.id (some surface)
  pure ({builder with tx}, advance state unit)

def finish (builder : Builder) (field : Field) (state : State) : IO Builder := do
  let store := builder.tx.base.db.objects.store
  let ref ← store.put (Summary.encode ⟨state.count, state.bytes⟩)
  let mut tx ← builder.tx.set (layoutKey builder.owner field) (some ref)
  if field == .work && (← tx.tableGet workSurfaceReady builder.owner.id).isNone then
    tx ← tx.tableSet workSurfaceReady builder.owner.id (some builder.owner)
    tx ← tx.setCount workSurfacePopulation ((← tx.count workSurfacePopulation) + 1)
  pure {builder with tx}

end Eggshell.DB.SurfaceLayout
