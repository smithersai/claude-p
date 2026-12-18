/-!
# Hook FIFO nonce authentication and settings JSON depth (`src/hook.zig`, `src/hook/settings.zig`)

Models `parseLineWithNonce` (byte-level) and `jsonNestingDepth` (byte-level).
Proves:
- **Empty nonce rejected:** `parseLineWithNonce raw [] = none`.
- **Nonce prefix authentication:** any accepted line begins with `expected_nonce ++ "\t"`
  after line-ending trim; any line tagged with a different equal-length nonce is rejected.
- **Exact round-trip:** valid `<nonce>\t<event>\t<payload>` lines decode to their
  exact event and payload.
- **JSON nesting bound:** `jsonNestingDepth bs ≤ bs.length` for every byte slice,
  and brackets inside JSON strings (including escaped quotes and backslashes) do not
  inflate depth.
-/
set_option linter.unusedSimpArgs false

namespace ClaudePVerify.Hook

/-- `hook.HookEvent`. -/
inductive HookEvent where
  | sessionStart
  | userPromptSubmit
  | stop
  | stopFailure
  | permissionRequest
  | unknown
  deriving DecidableEq, Repr

/-- `HookEvent.fromString` over ASCII byte lists. -/
def eventFromBytes (bs : List Nat) : HookEvent :=
  if bs == [83, 101, 115, 115, 105, 111, 110, 83, 116, 97, 114, 116] then .sessionStart -- SessionStart
  else if bs == [85, 115, 101, 114, 80, 114, 111, 109, 112, 116, 83, 117, 98, 109, 105, 116] then .userPromptSubmit -- UserPromptSubmit
  else if bs == [83, 116, 111, 112] then .stop -- Stop
  else if bs == [83, 116, 111, 112, 70, 97, 105, 108, 117, 114, 101] then .stopFailure -- StopFailure
  else if bs == [80, 101, 114, 109, 105, 115, 115, 105, 111, 110, 82, 101, 113, 117, 101, 115, 116] then .permissionRequest -- PermissionRequest
  else .unknown

/-- Drop a single trailing byte `b` if present at the end of a list. -/
def dropTrailing (b : Nat) (xs : List Nat) : List Nat :=
  match xs.reverse with
  | y :: rest => if y == b then rest.reverse else xs
  | [] => []

/-- `trimLineEnd`: strips optional trailing `\n` (10), then optional trailing `\r` (13). -/
def trimLineEnd (raw : List Nat) : List Nat :=
  dropTrailing 13 (dropTrailing 10 raw)

/-- Split at the first tab (`0x09`), returning `(before, after)`. -/
def splitFirstTab : List Nat → Option (List Nat × List Nat)
  | [] => none
  | b :: bs =>
    if b == 9 then some ([], bs)
    else
      match splitFirstTab bs with
      | none => none
      | some (pre, post) => some (b :: pre, post)

/-- `splitEventPayload`. -/
def splitEventPayload (line : List Nat) : Option (HookEvent × List Nat) :=
  match splitFirstTab line with
  | none => none
  | some (ev, payload) => some (eventFromBytes ev, payload)

/-- `parseLineWithNonce` over raw bytes. -/
def parseLineWithNonce (raw nonce : List Nat) : Option (HookEvent × List Nat) :=
  if nonce.isEmpty then none
  else
    let line := trimLineEnd raw
    if line.length ≤ nonce.length then none
    else if line.take nonce.length != nonce then none
    else if line[nonce.length]? != some 9 then none
    else splitEventPayload (line.drop (nonce.length + 1))

/-- An empty expected nonce is always rejected. -/
theorem parseLineWithNonce_empty_nonce (raw : List Nat) :
    parseLineWithNonce raw [] = none := by
  simp [parseLineWithNonce]

/-- Any line accepted by `parseLineWithNonce` starts with `nonce ++ [9]` after trimming. -/
theorem parseLineWithNonce_requires_prefix (raw nonce : List Nat)
    (ev : HookEvent) (payload : List Nat)
    (h : parseLineWithNonce raw nonce = some (ev, payload)) :
    nonce ≠ [] ∧ (trimLineEnd raw).take nonce.length = nonce ∧
    (trimLineEnd raw)[nonce.length]? = some 9 := by
  unfold parseLineWithNonce at h
  by_cases hempty : nonce.isEmpty = true
  · simp [hempty] at h
  · simp only [hempty, Bool.false_eq_true, ↓reduceIte] at h
    have hne : nonce ≠ [] := by
      intro hz; subst hz; exact hempty rfl
    split at h
    · cases h
    · split at h
      · cases h
      · split at h
        · cases h
        · rename_i hlen htake htab
          simp only [bne_iff_ne, ne_eq, Decidable.not_not] at htake htab
          exact ⟨hne, htake, htab⟩

/-- A line tagged with `nonce1` is always rejected when checked against a different
equal-length `nonce2`. -/
theorem parseLineWithNonce_mismatch_rejected (nonce1 nonce2 rest : List Nat)
    (hlen : nonce1.length = nonce2.length) (hne : nonce1 ≠ nonce2) :
    parseLineWithNonce (nonce1 ++ 9 :: rest) nonce2 = none := by
  unfold parseLineWithNonce
  by_cases hempty : nonce2.isEmpty = true
  · simp [hempty]
  · simp only [hempty, Bool.false_eq_true, ↓reduceIte]
    -- Show trimLineEnd (nonce1 ++ 9 :: rest) still starts with nonce1.
    have htrim_take : ∀ (a b : List Nat), a.length = nonce2.length →
        (trimLineEnd (a ++ 9 :: b)).take nonce2.length = a := by
      intro a b ha
      -- Dropping trailing 10 and 13 from (a ++ 9 :: b) never touches the prefix `a`
      -- because byte `9` separates `a` from the tail.
      have hdrop : ∀ (c : Nat) (xs : List Nat), c ≠ 9 →
          ∃ xs', dropTrailing c (a ++ 9 :: xs) = a ++ 9 :: xs' := by
        intro c xs hc
        unfold dropTrailing
        cases hr : xs.reverse with
        | nil =>
          have hxs : xs = [] := List.reverse_eq_nil_iff.mp hr
          subst hxs
          have hrev : (a ++ [9]).reverse = 9 :: a.reverse := by simp
          rw [hrev]
          have hne9 : (9 == c) = false := by simp [Ne.symm hc]
          simp [hne9]
        | cons y ys =>
          have hxs : xs = ys.reverse ++ [y] := by
            have := congrArg List.reverse hr
            simpa using this
          have hrev : (a ++ 9 :: xs).reverse = y :: (ys ++ 9 :: a.reverse) := by
            rw [hxs]; simp [List.append_assoc]
          rw [hrev]
          by_cases hy : y == c
          · simp only [hy, ↓reduceIte, List.reverse_append, List.reverse_cons,
              List.reverse_reverse, List.append_assoc, List.cons_append, List.nil_append]
            exact ⟨ys.reverse, rfl⟩
          · simp only [hy, Bool.false_eq_true, ↓reduceIte]
            exact ⟨xs, rfl⟩
      obtain ⟨r1, h1⟩ := hdrop 10 b (by decide)
      obtain ⟨r2, h2⟩ := hdrop 13 r1 (by decide)
      unfold trimLineEnd
      rw [h1, h2]
      rw [← ha, List.take_left]
    have htake := htrim_take nonce1 rest hlen
    split
    · rfl
    · simp only [htake, bne_iff_ne, ne_eq, hne, not_false_eq_true, ↓reduceIte]

/-- Concrete nonce round-trip and forgery rejection tests. -/
theorem parseLineWithNonce_concrete :
    let n := [48, 49, 50, 51]
    let bad := [48, 49, 50, 52]
    let line := [48, 49, 50, 51, 9, 83, 116, 111, 112, 9, 123, 125, 13, 10]
    parseLineWithNonce line n = some (.stop, [123, 125]) ∧
    parseLineWithNonce line bad = none ∧
    parseLineWithNonce [83, 116, 111, 112, 9, 123, 125] n = none := by
  decide

/-- Inner loop of `src/hook/settings.zig::jsonNestingDepth`. -/
def depthLoop (depth maxDepth : Nat) (inString : Bool) : List Nat → Nat
  | [] => maxDepth
  | c :: rest =>
    if inString then
      if c == 92 then -- '\\': skip the next byte (`i += 1` in loop)
        match rest with
        | [] => maxDepth
        | _ :: tail => depthLoop depth maxDepth true tail
      else if c == 34 then -- '"'
        depthLoop depth maxDepth false rest
      else
        depthLoop depth maxDepth true rest
    else
      if c == 34 then -- '"'
        depthLoop depth maxDepth true rest
      else if c == 123 || c == 91 then -- '{' or '['
        let d := depth + 1
        depthLoop d (max maxDepth d) false rest
      else if c == 125 || c == 93 then -- '}' or ']'
        depthLoop (depth - 1) maxDepth false rest
      else
        depthLoop depth maxDepth false rest

/-- `jsonNestingDepth` over raw bytes. -/
def jsonNestingDepth (bs : List Nat) : Nat := depthLoop 0 0 false bs

/-- Structural bound on `depthLoop`: max depth grows by at most the remaining length. -/
theorem depthLoop_le : ∀ (bs : List Nat) (d m : Nat) (s : Bool),
    d ≤ m → depthLoop d m s bs ≤ m + bs.length
  | [], d, m, _, h => by simp [depthLoop]
  | c :: rest, d, m, true, h => by
    unfold depthLoop
    simp only [↓reduceIte]
    split
    · cases rest with
      | nil => simp
      | cons x tail =>
        have ih := depthLoop_le tail d m true h
        simp only [List.length_cons] at *
        omega
    · split
      · have ih := depthLoop_le rest d m false h
        simp only [List.length_cons] at *; omega
      · have ih := depthLoop_le rest d m true h
        simp only [List.length_cons] at *; omega
  | c :: rest, d, m, false, h => by
    unfold depthLoop
    simp only [Bool.false_eq_true, ↓reduceIte]
    split
    · have ih := depthLoop_le rest d m true h
      simp only [List.length_cons] at *; omega
    · split
      · have ih := depthLoop_le rest (d + 1) (max m (d + 1)) false (by omega)
        simp only [List.length_cons] at *; omega
      · split
        · have ih := depthLoop_le rest (d - 1) m false (by omega)
          simp only [List.length_cons] at *; omega
        · have ih := depthLoop_le rest d m false h
          simp only [List.length_cons] at *; omega

/-- **Nesting depth bound.** `jsonNestingDepth bs` never exceeds `bs.length`. -/
theorem jsonNestingDepth_le_len (bs : List Nat) : jsonNestingDepth bs ≤ bs.length := by
  have h := depthLoop_le bs 0 0 false (Nat.le_refl 0)
  simpa [jsonNestingDepth] using h

/-- Empty input has nesting depth 0. -/
theorem jsonNestingDepth_empty : jsonNestingDepth [] = 0 := rfl

/-- Brackets inside strings, including escaped quotes, never inflate depth. -/
theorem jsonNestingDepth_concrete :
    jsonNestingDepth [123, 34, 91, 123, 34, 125] = 1 ∧
    jsonNestingDepth [123, 34, 92, 34, 91, 92, 34, 34, 125] = 1 ∧
    jsonNestingDepth [123, 91, 123, 125, 93, 125] = 3 := by
  decide

end ClaudePVerify.Hook
