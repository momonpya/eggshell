module

public import Std.Data.HashMap.Lemmas

@[expose] public section
namespace Eggshell.DemandMemo

/-- Optional query-local derived state. Keys must contain every input to the
calculation; a new request starts a new cache. Hashes only choose buckets. -/
abbrev Cache (κ α : Type) [BEq κ] [Hashable κ] := Std.HashMap κ α

def Valid [BEq κ] [Hashable κ] (evaluate : κ → α) (cache : Cache κ α) : Prop :=
  ∀ key value, cache[key]? = some value → value = evaluate key

def Supported [BEq κ] [Hashable κ] (keys : List κ) (cache : Cache κ α) : Prop :=
  ∀ key value, cache[key]? = some value → key ∈ keys

/-- Keep only this pass's demanded entries. A repeated key in the same pass
uses the new cache; otherwise a previous result is reused or computed once.
The ordered output still contains every occurrence, including duplicates.
Failed computations are not installed as negative/empty answers. -/
def runM [Monad m] [BEq κ] [Hashable κ] (evaluate : κ → m α)
    (previous : Cache κ α) : List κ → Cache κ α → m (List α × Cache κ α)
  | [], current => pure ([], current)
  | key :: rest, current => do
    let value ← match current[key]? <|> previous[key]? with
      | some value => pure value
      | none => evaluate key
    let (values, next) ← runM evaluate previous rest (current.insert key value)
    pure (value :: values, next)

def refreshM [Monad m] [BEq κ] [Hashable κ] (evaluate : κ → m α)
    (previous : Cache κ α) (keys : List κ) : m (List α × Cache κ α) :=
  runM evaluate previous keys {}

/-- Effect equality, including a failing evaluator: a hit never executes
that key's computation. Subsequent demands still run in their original order. -/
theorem runM_hit [Monad m] [LawfulMonad m] [BEq κ] [Hashable κ]
    (evaluate : κ → m α) (previous current : Cache κ α) (key : κ) (rest : List κ)
    (value : α) (found : (current[key]? <|> previous[key]?) = some value) :
    runM evaluate previous (key :: rest) current = (do
      let (values, next) ← runM evaluate previous rest (current.insert key value)
      pure (value :: values, next)) := by
  simp [runM, found]

theorem refreshM_empty [Monad m] [BEq κ] [Hashable κ]
    (evaluate : κ → m α) (previous : Cache κ α) :
    refreshM evaluate previous [] = pure ([], {}) := rfl

theorem empty_valid [BEq κ] [Hashable κ] (evaluate : κ → α) :
    Valid evaluate ({} : Cache κ α) := by
  simp [Valid]

theorem insert_valid [BEq κ] [LawfulBEq κ] [Hashable κ]
    (evaluate : κ → α) (cache : Cache κ α) (valid : Valid evaluate cache)
    (key : κ) (value : α) (exact : value = evaluate key) :
    Valid evaluate (cache.insert key value) := by
  intro query result found
  rw [Std.HashMap.getElem?_insert] at found
  split at found
  · have same : key = query := by simpa using ‹(key == query) = true›
    subst query
    exact (Option.some.inj found).symm.trans exact
  · exact valid query result found

/-- One demanded scalar. A failed evaluation leaves the caller's previous
cache intact; hits execute no source action. -/
def getM [Monad m] [BEq κ] [Hashable κ] (evaluate : κ → m α)
    (cache : Cache κ α) (key : κ) : m (α × Cache κ α) := do
  if let some value := cache[key]? then return (value, cache)
  let value ← evaluate key
  pure (value, cache.insert key value)

theorem getM_hit [Monad m] [BEq κ] [Hashable κ] (evaluate : κ → m α)
    (cache : Cache κ α) (key : κ) (value : α) (found : cache[key]? = some value) :
    getM evaluate cache key = pure (value, cache) := by
  simp [getM, found]

theorem getM_exact [BEq κ] [LawfulBEq κ] [Hashable κ]
    (evaluate : κ → α) (cache : Cache κ α) (valid : Valid evaluate cache) (key : κ) :
    let result := (getM (m := Id) (fun key => pure (evaluate key)) cache key).run
    result.1 = evaluate key ∧ Valid evaluate result.2 := by
  cases found : cache[key]? with
  | none =>
    exact ⟨by simp [getM, found], by
      simpa [getM, found] using insert_valid evaluate cache valid key (evaluate key) rfl⟩
  | some value => simpa [getM, found] using And.intro (valid key value found) valid

/-- Request-local memo for immutable scalar readers. The enclosing request
owns source validation and drops this cache at completion or failure. -/
def create [BEq κ] [Hashable κ] (evaluate : κ → IO α) : IO (κ → IO α) := do
  let cache ← IO.mkRef ({} : Cache κ α)
  pure fun key => do
    let (value, next) ← getM evaluate (← cache.get) key
    cache.set next
    pure value

/-- Reuse is equal to fresh evaluation for any changed demand list. In
particular a newly requested key is evaluated even if all old keys still fit. -/
theorem run_exact [BEq κ] [LawfulBEq κ] [Hashable κ]
    (evaluate : κ → α) (previous : Cache κ α) (oldValid : Valid evaluate previous)
    (keys : List κ) (current : Cache κ α) (currentValid : Valid evaluate current) :
    let result := (runM (m := Id) (fun key => pure (evaluate key)) previous keys current).run
    result.1 = keys.map evaluate ∧ Valid evaluate result.2 := by
  induction keys generalizing current with
  | nil => exact ⟨rfl, currentValid⟩
  | cons key rest ih =>
    have chosen : ∀ value, (current[key]? <|> previous[key]?) = some value →
        value = evaluate key := by
      intro result found
      cases first : current[key]? with
      | some value =>
        have same : value = result := by simpa [first] using found
        subst result
        exact currentValid key value first
      | none =>
        exact oldValid key result (by simpa [first] using found)
    have step := ih (current.insert key (evaluate key))
      (insert_valid evaluate current currentValid key (evaluate key) rfl)
    cases found : current[key]? <|> previous[key]? with
    | none =>
      simpa only [runM, found, Id.run_bind, Id.run_pure, List.map_cons, List.cons.injEq, true_and]
        using step
    | some value =>
      have same := chosen value found
      subst value
      simpa only [runM, found, Id.run_bind, Id.run_pure, List.map_cons, List.cons.injEq, true_and]
        using step

theorem refresh_exact [BEq κ] [LawfulBEq κ] [Hashable κ]
    (evaluate : κ → α) (previous : Cache κ α) (valid : Valid evaluate previous)
    (keys : List κ) :
    let result := (refreshM (m := Id) (fun key => pure (evaluate key)) previous keys).run
    result.1 = keys.map evaluate ∧ Valid evaluate result.2 :=
  run_exact evaluate previous valid keys {} (empty_valid evaluate)

theorem run_supported [BEq κ] [LawfulBEq κ] [Hashable κ]
    (evaluate : κ → α) (previous : Cache κ α) (keys : List κ)
    (current : Cache κ α) (before : List κ) (supported : Supported before current) :
    Supported (before ++ keys)
      (runM (m := Id) (fun key => pure (evaluate key)) previous keys current).run.2 := by
  induction keys generalizing current before with
  | nil => simpa [runM] using supported
  | cons key rest ih =>
    have next (value : α) : Supported (before ++ [key]) (current.insert key value) := by
      intro query result found
      rw [Std.HashMap.getElem?_insert] at found
      split at found
      · have same : key = query := by simpa using ‹(key == query) = true›
        simp [same]
      · exact List.mem_append_left _ (supported query result found)
    cases found : current[key]? <|> previous[key]? with
    | none =>
      simpa only [runM, found, Id.run_bind, Id.run_pure, List.append_assoc, List.singleton_append] using
        ih (current.insert key (evaluate key)) (before ++ [key]) (next (evaluate key))
    | some value =>
      simpa only [runM, found, Id.run_bind, Id.run_pure, List.append_assoc, List.singleton_append] using
        ih (current.insert key value) (before ++ [key]) (next value)

/-- Obsolete demands cannot accumulate across successive passes. This is a
retention property, not an assertion about the allocator's resident bytes. -/
theorem refresh_supported [BEq κ] [LawfulBEq κ] [Hashable κ]
    (evaluate : κ → α) (previous : Cache κ α) (keys : List κ) :
    Supported keys
      (refreshM (m := Id) (fun key => pure (evaluate key)) previous keys).run.2 := by
  simpa [refreshM] using run_supported evaluate previous keys {} [] (by simp [Supported])

end Eggshell.DemandMemo
