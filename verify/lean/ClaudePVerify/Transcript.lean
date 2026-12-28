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

/-- One usage field for two named messages plus any anonymous messages.
A present slot counts as a turn even when its value is zero. A terminal
override applies to just the current result, including an explicit zero. -/
structure Ledger where
  left : Option Nat := none
  right : Option Nat := none
  anonymous : Nat := 0
  count : Nat := 0
  terminal : Option Nat := none

inductive Change where
  | named (left : Bool) (amount : Option Nat)
  | anonymous (amount : Option Nat)
  | result (amount : Option Nat)

/-- A named message receives partial snapshots. Missing or zero fields
do not erase the last positive amount. -/
def snapshot (old amount : Option Nat) : Option Nat :=
  some (if amount.getD 0 = 0 then old.getD 0 else amount.getD 0)

def accept (s : Ledger) : Change → Ledger
  | .named true n => { s with left := snapshot s.left n, terminal := none }
  | .named false n => { s with right := snapshot s.right n, terminal := none }
  | .anonymous n =>
    { s with anonymous := satAdd s.anonymous (n.getD 0), count := s.count + 1, terminal := none }
  | .result n => { s with terminal := n }

def reported (s : Ledger) : Nat :=
  s.terminal.getD (satAdd s.anonymous (satAdd (s.left.getD 0) (s.right.getD 0)))

def turns (s : Ledger) : Nat :=
  min (2^32 - 1) (s.count + s.left.isSome.toNat + s.right.isSome.toNat)

/-- Reverse reference used by the structured transcript property. -/
def latestPositive (fallback : Nat) : List (Option Nat) → Nat
  | [] => fallback
  | n :: rest => if n.getD 0 = 0 then latestPositive fallback rest else n.getD 0

theorem latest_append (xs ys : List (Option Nat)) (fallback : Nat) :
    latestPositive fallback (xs ++ ys) = latestPositive (latestPositive fallback ys) xs := by
  induction xs with
  | nil => rfl
  | cons x xs ih => simp [latestPositive, ih]

/-- For one named message, after filtering UUIDs, streaming snapshots
give the same counter as a backwards search for the last positive field. -/
theorem snapshots_match_backward_scan (xs : List (Option Nat)) (old : Option Nat) :
    (xs.foldl snapshot old).getD 0 = latestPositive (old.getD 0) xs.reverse := by
  induction xs generalizing old with
  | nil => rfl
  | cons x xs ih =>
    rw [List.foldl_cons, ih, List.reverse_cons, latest_append]
    simp [latestPositive, snapshot]

theorem zero_snapshot_preserves_usage (s : Ledger) (side : Bool) :
    reported (accept s (.named side (some 0))) = reported { s with terminal := none } := by
  cases side <;> rfl

theorem missing_snapshot_preserves_usage (s : Ledger) (side : Bool) :
    reported (accept s (.named side none)) = reported { s with terminal := none } := by
  cases side <;> rfl

/-- Last positive update wins, even if the previous value was larger. -/
theorem snapshot_replaces_previous (s : Ledger) (side : Bool) (old : Option Nat)
    (n : Nat) (positive : n ≠ 0) :
    accept (accept s (.named side old)) (.named side (some n)) =
    accept s (.named side (some n)) := by
  cases side <;> simp [accept, snapshot, positive]

theorem repeated_id_counts_once (s : Ledger) (side : Bool) (x y : Option Nat) :
    turns (accept (accept s (.named side x)) (.named side y)) =
    turns (accept s (.named side x)) := by
  cases side <;> rfl

theorem distinct_updates_commute (s : Ledger) (x y : Option Nat) :
    accept (accept s (.named true x)) (.named false y) =
    accept (accept s (.named false y)) (.named true x) := by
  rfl

theorem result_zero_overrides (s : Ledger) : reported (accept s (.result (some 0))) = 0 := by
  rfl

theorem stale_result_ignored (s : Ledger) (n : Option Nat) (next : Change) :
    accept (accept s (.result n)) next = accept s next := by
  cases next with
  | named side _ => cases side <;> rfl
  | anonymous _ => rfl
  | result _ => rfl

abbrev Record := Option String × Change
abbrev Accounting := List String × Ledger

def ingest (s : Accounting) (row : Record) : Accounting :=
  let decision := observe s.1 row.1
  (decision.1, if decision.2 then accept s.2 row.2 else s.2)

theorem ingest_remembers (s : Accounting) (id : String) (change : Change) :
    id ∈ (ingest s (some id, change)).1 := by
  by_cases h : id ∈ s.1 <;> simp [ingest, observe, h]

theorem fold_keeps_seen (rows : List Record) (s : Accounting) (id : String) (h : id ∈ s.1) :
    id ∈ (rows.foldl ingest s).1 := by
  induction rows generalizing s with
  | nil => exact h
  | cons row tail ih => exact ih (ingest s row) (observe_keeps_seen s.1 row.1 id h)

/-- A duplicate UUID cannot change the counters or clear a result override,
even when other records intervene and the duplicate has a different payload. -/
theorem replay_after_any_suffix (s : Accounting) (rows : List Record) (id : String)
    (first replay : Change) :
    let after := rows.foldl ingest (ingest s (some id, first))
    ingest after (some id, replay) = after := by
  have h := fold_keeps_seen rows _ id (ingest_remembers s id first)
  let after := rows.foldl ingest (ingest s (some id, first))
  change ((observe after.1 (some id)).1,
    if (observe after.1 (some id)).2 then accept after.2 replay else after.2) = after
  rw [observe_duplicate_skipped _ id h]
  rfl

/-- Each bit records whether the final text after an accepted terminal
record matches Stop. Track the count and last matching position in the
resumed slice. The positions here count records, not bytes. -/
def markStop (s : Nat × Option Nat) (hit : Bool) : Nat × Option Nat :=
  (s.1 + 1, if hit then some (s.1 + 1) else s.2)

def stopLength (hits : List Bool) : Nat :=
  let s := hits.foldl markStop (0, none)
  s.2.getD s.1

theorem mark_count (xs : List Bool) (s : Nat × Option Nat) :
    (xs.foldl markStop s).1 = s.1 + xs.length := by
  induction xs generalizing s with
  | nil => rfl
  | cons x xs ih =>
    rw [List.foldl_cons, ih, List.length_cons]
    simp only [markStop]
    omega

theorem misses_keep_mark (n : Nat) (s : Nat × Option Nat) :
    ((List.replicate n false).foldl markStop s).2 = s.2 := by
  induction n generalizing s with
  | zero => rfl
  | succ n ih =>
    rw [List.replicate_succ, List.foldl_cons, ih]
    rfl

/-- A later match supersedes all earlier responses. Stale records
following it cannot extend the selected prefix. -/
theorem stop_chooses_last (xs : List Bool) (n : Nat) :
    stopLength (xs ++ [true] ++ List.replicate n false) = xs.length + 1 := by
  unfold stopLength
  simp only [List.foldl_append, misses_keep_mark, List.foldl_cons, List.foldl_nil]
  simp [markStop, mark_count]

theorem stop_without_match (n : Nat) :
    stopLength (List.replicate n false) = n := by
  simp [stopLength, misses_keep_mark, mark_count]

end ClaudePVerify.Transcript
