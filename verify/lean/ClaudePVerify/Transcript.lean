/-!
# Transcript accounting (`src/transcript.zig`, `src/transcript/file.zig`, `src/daemon/turn.zig`)

Models `Usage.add` (per-field `+|=` on `u64`), the `seen_records` uuid
dedup, the `--resume` offset scoping of `parseFileFromOffset`, and the byte
range `readFileRange` requests.
-/
set_option linter.unusedSimpArgs false

namespace ClaudePVerify.Transcript

/-- `maxInt(u64)`. -/
def u64Max : Nat := 2 ^ 64 - 1

/-- `a +| b` on `u64`. -/
def satAdd (a b : Nat) : Nat := min u64Max (a + b)

theorem satAdd_le_max (a b : Nat) : satAdd a b ≤ u64Max := by
  unfold satAdd
  omega

/-- A counter never decreases when a record is added. -/
theorem satAdd_monotone {a : Nat} (b : Nat) (ha : a ≤ u64Max) : a ≤ satAdd a b := by
  unfold satAdd
  omega

/-- Below the cap the counter is the exact sum. -/
theorem satAdd_exact {a b : Nat} (h : a + b ≤ u64Max) : satAdd a b = a + b := by
  unfold satAdd
  omega

/-- At the cap the counter saturates instead of wrapping. -/
theorem satAdd_saturates {a b : Nat} (h : u64Max ≤ a + b) : satAdd a b = u64Max := by
  unfold satAdd
  omega

theorem satAdd_comm (a b : Nat) : satAdd a b = satAdd b a := by
  unfold satAdd
  omega

/-- Totals do not depend on how records are grouped. -/
theorem satAdd_assoc (a b c : Nat) : satAdd (satAdd a b) c = satAdd a (satAdd b c) := by
  unfold satAdd
  omega

/-- `transcript.Usage`. -/
structure Usage where
  input : Nat
  output : Nat
  cacheRead : Nat
  cacheCreation : Nat

/-- `Usage.add`. -/
def Usage.add (t u : Usage) : Usage :=
  { input := satAdd t.input u.input
    output := satAdd t.output u.output
    cacheRead := satAdd t.cacheRead u.cacheRead
    cacheCreation := satAdd t.cacheCreation u.cacheCreation }

/-- Every field fits `u64`. -/
structure Usage.Valid (u : Usage) : Prop where
  input : u.input ≤ u64Max
  output : u.output ≤ u64Max
  cacheRead : u.cacheRead ≤ u64Max
  cacheCreation : u.cacheCreation ≤ u64Max

theorem usage_add_valid (t u : Usage) : (t.add u).Valid :=
  { input := satAdd_le_max _ _
    output := satAdd_le_max _ _
    cacheRead := satAdd_le_max _ _
    cacheCreation := satAdd_le_max _ _ }

/-- Reported usage never decreases as records are folded in. -/
theorem usage_add_monotone (t u : Usage) (h : t.Valid) :
    t.input ≤ (t.add u).input ∧ t.output ≤ (t.add u).output ∧
    t.cacheRead ≤ (t.add u).cacheRead ∧ t.cacheCreation ≤ (t.add u).cacheCreation :=
  ⟨satAdd_monotone _ h.input, satAdd_monotone _ h.output,
   satAdd_monotone _ h.cacheRead, satAdd_monotone _ h.cacheCreation⟩

/-- The uuid check in `acceptRecord`: the new seen set and whether to parse. -/
def observe (seen : List String) : Option String → List String × Bool
  | none => (seen, true)
  | some id => if id ∈ seen then (seen, false) else (id :: seen, true)

/-- A replayed record is skipped. -/
theorem observe_duplicate_skipped (seen : List String) (id : String) (h : id ∈ seen) :
    observe seen (some id) = (seen, false) := by
  simp [observe, h]

/-- A new record is parsed and remembered. -/
theorem observe_fresh_parsed (seen : List String) (id : String) (h : id ∉ seen) :
    observe seen (some id) = (id :: seen, true) := by
  simp [observe, h]

/-- The same uuid is never parsed twice in a row, whatever came before. -/
theorem observe_second_occurrence_skipped (seen : List String) (id : String) :
    (observe (observe seen (some id)).1 (some id)).2 = false := by
  by_cases h : id ∈ seen <;> simp [observe, h]

/-- Dedup never forgets a uuid. -/
theorem observe_keeps_seen (seen : List String) (u : Option String) (x : String) (h : x ∈ seen) :
    x ∈ (observe seen u).1 := by
  cases u with
  | none => exact h
  | some id => by_cases hi : id ∈ seen <;> simp [observe, hi, h]

/-- **Resume offset isolation.** Parsing from the pre-prompt offset sees
exactly the bytes appended after it. -/
theorem drop_prefix {α : Type} : ∀ (pre appended : List α),
    (pre ++ appended).drop pre.length = appended
  | [], _ => rfl
  | _ :: xs, appended => by simp [drop_prefix xs appended]

/-- The buffer length `readFileRange` allocates: `end -| start`. -/
def rangeLen (start stop : Nat) : Nat := stop - start

/-- A read of at most `rangeLen` bytes stays inside `[start, stop]`. -/
theorem read_stays_in_range {start stop done : Nat} (hd : done ≤ rangeLen start stop)
    (hpos : 0 < done) : start + done ≤ stop := by
  unfold rangeLen at hd
  omega

/-- An inverted range reads nothing. -/
theorem inverted_range_is_empty {start stop : Nat} (h : stop ≤ start) : rangeLen start stop = 0 := by
  unfold rangeLen
  omega

end ClaudePVerify.Transcript
