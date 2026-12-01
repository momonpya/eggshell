module

public import Eggshell.DB.SortedRun

@[expose] public section
namespace Eggshell.DB.RunDirectory

/-- Run pages have physical addresses, never content-object identities. A
descriptor is constant in the number of rows represented by its subtree. -/
structure Ref (ρ : Type) where
  address : ρ
  first : Radix.Key
  last : Radix.Key
  depth : Nat
  rows : Nat
  pages : Nat
  deriving BEq, DecidableEq, Lean.ToJson, Lean.FromJson

def Ref.valid (ref : Ref ρ) : Bool :=
  compare ref.first ref.last != .gt && 0 < ref.rows && 0 < ref.pages &&
    ref.depth < ref.pages && ref.depth ≤ ref.pages.log2 + 1

theorem Ref.valid_depth (ref : Ref ρ) (accepted : ref.valid = true) :
    ref.depth ≤ ref.pages.log2 + 1 := by
  simp only [valid, Bool.and_eq_true, decide_eq_true_eq] at accepted
  exact accepted.2

def codec (address : Wire.Codec ρ) : Wire.Codec (Ref ρ) :=
  (address.product (Wire.bits.product (Wire.bits.product
    (Wire.natural.product (Wire.natural.product Wire.natural))))).iso
    (fun ref => (ref.address, ref.first, ref.last, ref.depth, ref.rows, ref.pages))
    (fun (address, first, last, depth, rows, pages) => ⟨address, first, last, depth, rows, pages⟩)
    (by intro ref; cases ref; rfl)

structure Branch (ρ : Type) where
  left : Ref ρ
  right : Ref ρ

def Branch.codec (address : Wire.Codec ρ) : Wire.Codec (Branch ρ) :=
  ((RunDirectory.codec address).product (RunDirectory.codec address)).iso
    (fun branch => (branch.left, branch.right))
    (fun (left, right) => ⟨left, right⟩) (by intro branch; cases branch; rfl)

def Branch.valid (branch : Branch ρ) : Bool :=
  branch.left.valid && branch.right.valid && compare branch.left.last branch.right.first == .lt

def Branch.summary (branch : Branch ρ) (address : ρ) : Ref ρ :=
  ⟨address, branch.left.first, branch.right.last,
    max branch.left.depth branch.right.depth + 1,
    branch.left.rows + branch.right.rows, branch.left.pages + branch.right.pages⟩

def Branch.select (branch : Branch ρ) (key : Radix.Key) : Ref ρ :=
  if compare key branch.left.last == .gt then branch.right else branch.left

def Covers (ref : Ref ρ) (rows : List (SortedRun.Row α)) : Prop :=
  ∀ row ∈ rows, (compare ref.first row.1).isLE ∧ (compare row.1 ref.last).isLE

/-- The actual routing comparison selects exactly the same result as scanning
both children. Its storage premise names the verified key fences, not the
desired query answer; tombstones remain distinguishable from missing rows. -/
theorem select_exact (branch : Branch ρ) (resolve : Ref ρ → List (SortedRun.Row α))
    (ordered : compare branch.left.last branch.right.first = .lt)
    (left : Covers branch.left (resolve branch.left))
    (right : Covers branch.right (resolve branch.right)) (key : Radix.Key) :
    SortedRun.lookup (resolve (branch.select key)) key =
      SortedRun.lookup (resolve branch.left ++ resolve branch.right) key := by
  unfold Branch.select
  by_cases route : compare key branch.left.last = .gt
  · have absent : (resolve branch.left).find? (fun row => row.1 == key) = none := by
      apply List.find?_eq_none.mpr
      intro row member same
      have equal : row.1 = key := by simpa using same
      have bound := (left row member).2
      simp [equal, route] at bound
    simp [route, SortedRun.lookup, List.find?_append, absent]
  · have absent : (resolve branch.right).find? (fun row => row.1 == key) = none := by
      apply List.find?_eq_none.mpr
      intro row member same
      have equal : row.1 = key := by simpa using same
      have bound := Std.TransCmp.lt_of_lt_of_isLE ordered (right row member).1
      have contrary := Std.OrientedCmp.gt_of_lt bound
      exact route (by simpa only [equal] using contrary)
    simp [route, SortedRun.lookup, List.find?_append, absent]

theorem branch_decreases (branch : Branch ρ) (address : ρ) :
    branch.left.depth < (branch.summary address).depth ∧
    branch.right.depth < (branch.summary address).depth := by
  simp only [Branch.summary]
  omega

def tag : List UInt8 := [69, 71, 73, 1]

def Branch.encode (address : Wire.Codec ρ) (branch : Branch ρ) : ByteArray :=
  (tag ++ (Branch.codec address).encode branch).toByteArray

def Branch.decode (address : Wire.Codec ρ) (bytes : ByteArray) : Except String (Branch ρ) := do
  unless bytes.size ≤ 65536 && bytes.data.toList.take tag.length == tag do
    throw "invalid run directory page"
  let (branch, rest) ← (Branch.codec address).decode (bytes.data.toList.drop tag.length)
  unless rest.isEmpty && branch.valid do throw "invalid run child order or metadata"
  pure branch

theorem branch_roundtrip (address : Wire.Codec ρ) (branch : Branch ρ)
    (size : (branch.encode address).size ≤ 65536) (valid : branch.valid = true) :
    Branch.decode address (branch.encode address) = .ok branch := by
  have codec := (Branch.codec address).roundtrip branch []
  simp only [List.append_nil] at codec
  have sized : tag.length + ((Branch.codec address).encode branch).length ≤ 65536 := by
    simpa [Branch.encode] using size
  simp [Branch.decode, Branch.encode, sized, valid, codec, bind, Except.bind, pure, Except.pure]

def writeLeaf (append : ByteArray → IO ρ) (page : SortedRun.Prepared α value) : IO (Ref ρ) := do
  let some first := page.rows.head? | throw (IO.userError "an empty run has no leaf")
  let some last := page.rows.getLast? | throw (IO.userError "an empty run has no leaf")
  let address ← page.writeM append
  pure ⟨address, first.1, last.1, 0, page.rows.length, 1⟩

def writeBranch (address : Wire.Codec ρ) (append : ByteArray → IO ρ)
    (left right : Ref ρ) : IO (Ref ρ) := do
  let branch : Branch ρ := ⟨left, right⟩
  unless branch.valid do throw (IO.userError "overlapping or invalid run pages")
  unless (branch.summary left.address).valid do
    throw (IO.userError "run directory exceeds its logarithmic height bound")
  let bytes := branch.encode address
  unless bytes.size ≤ 65536 do throw (IO.userError "run directory descriptor needs external key storage")
  pure (branch.summary (← append bytes))

/-- The page-count frontier holds one completed subtree per occupied binary
rank. Appending writes only a new leaf and newly completed directory nodes. -/
abbrev Frontier (ρ : Type) := List (Option (Ref ρ))

def weight : Frontier ρ → Nat
  | [] => 0
  | none :: rest => 2 * weight rest
  | some _ :: rest => 1 + 2 * weight rest

def aligned (rank : Nat) : Frontier ρ → Prop
  | [] => True
  | none :: rest => aligned (rank + 1) rest
  | some ref :: rest => ref.depth = rank ∧ ref.pages = 2 ^ rank ∧ aligned (rank + 1) rest

def carryM [Monad m] (join : Ref ρ → Ref ρ → m (Ref ρ)) (ref : Ref ρ) :
    Frontier ρ → m (Frontier ρ)
  | [] => pure [some ref]
  | none :: rest => pure (some ref :: rest)
  | some prior :: rest => do
    let merged ← join prior ref
    let tail ← carryM join merged rest
    pure (none :: tail)

def contents (resolve : Ref ρ → List α) : Frontier ρ → List α
  | [] => []
  | none :: rest => contents resolve rest
  | some ref :: rest => contents resolve rest ++ resolve ref

theorem carry_weight (join : Ref ρ → Ref ρ → Ref ρ) (ref : Ref ρ) (frontier : Frontier ρ) :
    weight (carryM (m := Id) join ref frontier) = weight frontier + 1 := by
  induction frontier generalizing ref with
  | nil => rfl
  | cons slot rest ih =>
    cases slot with
    | none => simp only [carryM]; change 1 + 2 * weight rest = 2 * weight rest + 1; omega
    | some prior =>
      change 2 * weight (carryM (m := Id) join (join prior ref) rest) = (1 + 2 * weight rest) + 1
      rw [ih]; omega

theorem carry_aligned (join : Ref ρ → Ref ρ → Ref ρ)
    (joined : ∀ a b, (join a b).depth = max a.depth b.depth + 1 ∧ (join a b).pages = a.pages + b.pages)
    (ref : Ref ρ) (frontier : Frontier ρ) (rank : Nat)
    (depth : ref.depth = rank) (pages : ref.pages = 2 ^ rank) (prior : aligned rank frontier) :
    aligned rank (carryM (m := Id) join ref frontier) := by
  induction frontier generalizing rank ref with
  | nil => exact ⟨depth, pages, trivial⟩
  | cons slot rest ih =>
    cases slot with
    | none => exact ⟨depth, pages, prior⟩
    | some older =>
      obtain ⟨oldDepth, oldPages, tail⟩ := prior
      change aligned (rank + 1) (carryM (m := Id) join (join older ref) rest)
      apply ih (join older ref) (rank + 1)
      · rw [(joined older ref).1, oldDepth, depth, Nat.max_self]
      · rw [(joined older ref).2, oldPages, pages, Nat.pow_succ]
        omega
      · exact tail

theorem carry_exact (resolve : Ref ρ → List α) (join : Ref ρ → Ref ρ → Ref ρ)
    (exact : ∀ a b, resolve (join a b) = resolve a ++ resolve b)
    (ref : Ref ρ) (frontier : Frontier ρ) :
    contents resolve (carryM (m := Id) join ref frontier) = contents resolve frontier ++ resolve ref := by
  induction frontier generalizing ref with
  | nil => rfl
  | cons prior rest ih =>
    cases prior with
    | none => rfl
    | some prior =>
      change contents resolve (carryM (m := Id) join (join prior ref) rest) =
        (contents resolve rest ++ resolve prior) ++ resolve ref
      rw [ih, exact, List.append_assoc]

/-- Low ranks contain the newest pages. Joining from low to high preserves
order and avoids successively attaching tiny right children to a tall root. -/
def finishM [Monad m] (join : Ref ρ → Ref ρ → m (Ref ρ))
    (newer : Option (Ref ρ)) : Frontier ρ → m (Option (Ref ρ))
  | [] => pure newer
  | none :: rest => finishM join newer rest
  | some older :: rest => do
    let combined ← match newer with
      | none => pure older
      | some newer => join older newer
    finishM join (some combined) rest

theorem finish_exact (resolve : Ref ρ → List α) (join : Ref ρ → Ref ρ → Ref ρ)
    (exact : ∀ a b, resolve (join a b) = resolve a ++ resolve b)
    (newer : Option (Ref ρ)) (frontier : Frontier ρ) :
    ((finishM (m := Id) join newer frontier).toList.flatMap resolve) =
      contents resolve frontier ++ newer.toList.flatMap resolve := by
  induction frontier generalizing newer with
  | nil => rfl
  | cons slot rest ih =>
    cases slot with
    | none => exact ih newer
    | some older => cases newer with
      | none =>
        change (finishM (m := Id) join (some older) rest).toList.flatMap resolve =
          (contents resolve rest ++ resolve older) ++ []
        rw [ih]
        simp
      | some newer =>
        change (finishM (m := Id) join (some (join older newer)) rest).toList.flatMap resolve =
          (contents resolve rest ++ resolve older) ++ [newer].flatMap resolve
        rw [ih]
        simp [exact, List.append_assoc]

/-- A finished directory has at most one extra level above its highest
occupied binary rank. This is a height bound, not a wall-clock assertion. -/
theorem finish_depth (join : Ref ρ → Ref ρ → Ref ρ)
    (joined : ∀ a b, (join a b).depth = max a.depth b.depth + 1)
    (frontier : Frontier ρ) (rank : Nat) (newer : Option (Ref ρ))
    (prior : aligned rank frontier) (bound : ∀ ref, newer = some ref → ref.depth ≤ rank) :
    ∀ ref : Ref ρ, finishM (m := Id) join newer frontier = some ref → ref.depth ≤ rank + frontier.length := by
  induction frontier generalizing rank newer with
  | nil =>
    change ∀ ref, newer = some ref → ref.depth ≤ rank + 0
    simpa only [Nat.add_zero] using bound
  | cons slot rest ih =>
    cases slot with
    | none =>
      have next := ih (rank + 1) newer prior (by intro ref member; have := bound ref member; omega)
      intro ref accepted
      have result := next ref accepted
      simp only [List.length_cons]
      omega
    | some older =>
      obtain ⟨oldDepth, _, prior⟩ := prior
      cases newer with
      | none =>
        have next := ih (rank + 1) (some older) prior (by
          intro ref member; simp only [Option.some.injEq] at member
          subst ref; omega)
        intro ref accepted
        have result := next ref accepted
        simp only [List.length_cons]
        omega
      | some newer =>
        have newerDepth := bound newer rfl
        have next := ih (rank + 1) (some (join older newer)) prior (by
          intro ref member; simp only [Option.some.injEq] at member
          subst ref; rw [joined, oldDepth]; omega)
        intro ref accepted
        have result := next ref accepted
        simp only [List.length_cons]
        omega

structure Builder (ρ : Type) where
  frontier : Frontier ρ := []
  leaves : Nat := 0
  deriving Lean.ToJson, Lean.FromJson

/-- Decode-time checks are proportional to the logarithmic frontier, never
to all indexed rows. The page count also rules out long runs of empty slots. -/
def Builder.valid (builder : Builder ρ) : Bool := Id.run do
  if builder.frontier.length > builder.leaves.log2 + 1 then return false
  if weight builder.frontier != builder.leaves then return false
  if builder.leaves == 0 then return builder.frontier.isEmpty
  if (builder.frontier.getLast?.join).isNone then return false
  for (slot, rank) in builder.frontier.zipIdx do
    if let some ref := slot then
      if !ref.valid || ref.depth != rank || ref.pages != 2 ^ rank then return false
  return true

def Builder.push (address : Wire.Codec ρ) (append : ByteArray → IO ρ)
    (builder : Builder ρ) (page : SortedRun.Prepared α value) : IO (Builder ρ) := do
  unless builder.valid do throw (IO.userError "invalid run builder checkpoint")
  let ref ← writeLeaf append page
  let frontier ← carryM (writeBranch address append) ref builder.frontier
  let next := Builder.mk frontier (builder.leaves + 1)
  unless next.valid do throw (IO.userError "run builder did not preserve its rank invariant")
  pure next

def Builder.finish (address : Wire.Codec ρ) (append : ByteArray → IO ρ)
    (builder : Builder ρ) : IO (Option (Ref ρ)) := do
  unless builder.valid do throw (IO.userError "invalid run builder checkpoint")
  finishM (writeBranch address append) none builder.frontier

inductive Page (α ρ : Type) where
  | leaf (rows : List (SortedRun.Row α))
  | branch (children : Branch ρ)

/-- The same checked page transition is used by lookup and resumable merges.
Only one page is fetched; a merge cannot hide a full run read behind this API. -/
def load [BEq ρ] (value : Wire.Codec α) (address : Wire.Codec ρ)
    (fetch : ρ → IO ByteArray) (root : Ref ρ) : IO (Page α ρ) := do
  unless root.valid do throw (IO.userError "invalid run root metadata")
  let bytes ← fetch root.address
  if root.depth = 0 then
    let rows ← IO.ofExcept (SortedRun.decode value bytes)
    let some first := rows.head? | throw (IO.userError "empty run leaf")
    let some last := rows.getLast? | throw (IO.userError "empty run leaf")
    unless root.first == first.1 && root.last == last.1 && root.rows == rows.length && root.pages == 1 do
      throw (IO.userError "run leaf differs from its descriptor")
    pure (.leaf rows)
  else
    let branch ← IO.ofExcept (Branch.decode address bytes)
    unless branch.summary root.address == root do
      throw (IO.userError "run directory differs from its descriptor")
    pure (.branch branch)

structure Lookup (α : Type) (depth pages : Nat) where
  value : Option (Option α)
  reads : Nat
  bounded : reads ≤ depth + 1
  logarithmic : reads ≤ pages.log2 + 2

/-- A directory node contains only two descriptors. Point lookup opens one
child path and one leaf; it never loads a complete run or all its page roots. -/
def read [BEq ρ] (value : Wire.Codec α) (address : Wire.Codec ρ)
    (fetch : ρ → IO ByteArray) (root : Ref ρ) (key : Radix.Key) : IO (Lookup α root.depth root.pages) := do
  if valid : root.valid = true then
    have height := root.valid_depth valid
    match ← load value address fetch root with
    | .leaf rows => pure ⟨SortedRun.lookup rows key, 1, by omega, by omega⟩
    | .branch branch =>
      let child := branch.select key
      if descending : child.depth < root.depth then
        let next ← read value address fetch child key
        pure ⟨next.value, next.reads + 1, by have := next.bounded; omega,
          by have := next.bounded; omega⟩
      else throw (IO.userError "run directory height did not decrease")
  else throw (IO.userError "invalid run root metadata")
termination_by root.depth
decreasing_by exact descending

theorem reads_bounded (result : Lookup α depth pages) : result.reads ≤ depth + 1 := result.bounded

theorem reads_logarithmic (result : Lookup α depth pages) : result.reads ≤ pages.log2 + 2 :=
  result.logarithmic

end Eggshell.DB.RunDirectory
