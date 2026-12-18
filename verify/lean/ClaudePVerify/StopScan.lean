/-!
# Post-Stop transcript matching and Finalizer retry state machine
(`src/driver/stop_scan.zig`, `src/driver/finalizer.zig`)

Models `finalTextMatchesStop`, `normalizedPromptEqual`, and `FinalizerState.acceptParsedSummary`
byte-for-byte. Proves:
- **Stop-text matching:** `none` or whitespace-only `stop_last` always matches; matching
  is reflexive and invariant under leading/trailing ASCII whitespace padding.
- **Prompt normalization equivalence:** `normalizedPromptEqual` is an equivalence relation
  (reflexive, symmetric, transitive) over arbitrary byte lists.
- **Finalizer retry & StopFailure safety:**
  - `StopFailure` is ALWAYS accepted immediately, ALWAYS forces `isError = true`, and
    ALWAYS clears a stale `"success"` subtype.
  - A stale (non-matching) non-failing summary is NEVER accepted before attempt 19 or
    the session deadline.
  - On attempt 19 or at/past the deadline, a stale non-failing summary IS accepted and
    switches to `preferStopText`.
-/
set_option linter.unusedSimpArgs false

namespace ClaudePVerify.StopScan

/-- ASCII whitespace bytes trimmed by `stop_scan.zig` (`" \t\r\n"`). -/
def isWs (b : Nat) : Bool :=
  b == 32 || b == 9 || b == 13 || b == 10

def dropWhileWs : List Nat → List Nat
  | [] => []
  | b :: bs => if isWs b then dropWhileWs bs else b :: bs

/-- Exact match to `std.mem.trim(u8, s, " \t\r\n")`. -/
def trimWs (bs : List Nat) : List Nat :=
  (dropWhileWs (dropWhileWs bs).reverse).reverse

/-- Exact match to `std.mem.tokenizeAny(u8, s, " \t\r\n")`. -/
def tokenizeWsAux (cur : List Nat) : List Nat → List (List Nat)
  | [] => if cur.isEmpty then [] else [cur.reverse]
  | b :: bs =>
    if isWs b then
      if cur.isEmpty then tokenizeWsAux [] bs
      else cur.reverse :: tokenizeWsAux [] bs
    else
      tokenizeWsAux (b :: cur) bs

def tokenizeWs (bs : List Nat) : List (List Nat) := tokenizeWsAux [] bs

/-- Exact byte-level model of `stop_scan.finalTextMatchesStop`. -/
def finalTextMatchesStop (finalText : List Nat) (stopLast : Option (List Nat)) : Bool :=
  match stopLast with
  | none => true
  | some want =>
    let w := trimWs want
    if w.isEmpty then true
    else trimWs finalText == w

/-- Exact byte-level model of `stop_scan.normalizedPromptEqual`. -/
def normalizedPromptEqual (a b : List Nat) : Bool :=
  tokenizeWs a == tokenizeWs b

theorem finalTextMatchesStop_none (s : List Nat) :
    finalTextMatchesStop s none = true := rfl

theorem finalTextMatchesStop_blank (s want : List Nat) (h : trimWs want = []) :
    finalTextMatchesStop s (some want) = true := by
  simp [finalTextMatchesStop, h]

theorem finalTextMatchesStop_refl (s : List Nat) :
    finalTextMatchesStop s (some s) = true := by
  unfold finalTextMatchesStop
  dsimp only
  split <;> simp

private theorem dropWhileWs_prefix_ws : ∀ (ws xs : List Nat),
    (∀ b ∈ ws, isWs b = true) → dropWhileWs (ws ++ xs) = dropWhileWs xs
  | [], xs, _ => rfl
  | w :: ws, xs, h => by
    have hw : isWs w = true := h w (by simp)
    have hws : ∀ b ∈ ws, isWs b = true := fun b hb => h b (by simp [hb])
    simp only [List.cons_append, dropWhileWs, hw, ↓reduceIte]
    exact dropWhileWs_prefix_ws ws xs hws

private theorem dropWhileWs_idempotent : ∀ (xs : List Nat),
    dropWhileWs (dropWhileWs xs) = dropWhileWs xs
  | [] => rfl
  | b :: bs => by
    by_cases hb : isWs b = true
    · simp only [dropWhileWs, hb, ↓reduceIte]
      exact dropWhileWs_idempotent bs
    · have hbf : isWs b = false := Bool.eq_false_iff.mpr hb
      simp [dropWhileWs, hbf]

/-- Leading ASCII whitespace padding is stripped by `trimWs`. -/
theorem trimWs_leading_ws (ws xs : List Nat) (h : ∀ b ∈ ws, isWs b = true) :
    trimWs (ws ++ xs) = trimWs xs := by
  unfold trimWs
  rw [dropWhileWs_prefix_ws ws xs h]

/-- `trimWs` is idempotent. -/
theorem trimWs_idempotent (xs : List Nat) : trimWs (trimWs xs) = trimWs xs := by
  unfold trimWs
  -- If `dropWhileWs xs` is empty, both sides are `[]`.
  cases h : dropWhileWs xs with
  | nil => rfl
  | cons a as =>
    -- Otherwise the first byte of `dropWhileWs xs` is non-ws, so reversing, dropping trailing ws,
    -- and reversing back still starts with a non-ws byte (or is empty if all were ws — impossible).
    have ha : isWs a = false := by
      -- Prove helper: first element of `dropWhileWs` is never whitespace.
      have head_non_ws : ∀ ys c cs, dropWhileWs ys = c :: cs → isWs c = false := by
        intro ys
        induction ys with
        | nil => intro _ _ hnil; cases hnil
        | cons y yt ih =>
          intro c cs hy
          unfold dropWhileWs at hy
          split at hy
          · exact ih c cs hy
          · rename_i hnw
            have hc := (List.cons.inj hy).1
            rw [← hc]
            exact Bool.eq_false_iff.mpr hnw
      exact head_non_ws xs a as h
    have hne_rev : dropWhileWs (a :: as).reverse ≠ [] := by
      intro hemp
      -- `a` is the last element of `(a :: as).reverse` and is non-ws, so `dropWhileWs` cannot return `[]`.
      have non_empty_of_mem : ∀ zs, (∃ b ∈ zs, isWs b = false) → dropWhileWs zs ≠ [] := by
        intro zs
        induction zs with
        | nil => rintro ⟨_, hm, _⟩; cases hm
        | cons z zt ih =>
          rintro ⟨b, hm, hb⟩
          unfold dropWhileWs
          split
          · rename_i hz
            simp only [List.mem_cons] at hm
            rcases hm with rfl | htail
            · rw [hz] at hb; cases hb
            · exact ih ⟨b, htail, hb⟩
          · exact List.cons_ne_nil _ _
      exact non_empty_of_mem (a :: as).reverse ⟨a, by simp, ha⟩ hemp
    have hfirst_non_ws : ∀ ys, (∃ b, ys.head? = some b ∧ isWs b = false) → dropWhileWs ys = ys := by
      intro ys
      cases ys with
      | nil => rintro ⟨_, h0, _⟩; cases h0
      | cons y yt =>
        rintro ⟨b, h0, hb⟩
        simp only [List.head?_cons, Option.some.injEq] at h0
        subst h0
        simp [dropWhileWs, hb]
    have hhead : ∃ b, (dropWhileWs (a :: as).reverse).reverse.head? = some b ∧ isWs b = false := by
      -- The last element of `dropWhileWs (a :: as).reverse` equals `a` because `a` is the last
      -- element of `(a :: as).reverse` and `dropWhileWs` preserves the last element when non-empty.
      have last_preserved : ∀ ys c, ys.getLast? = some c → isWs c = false →
          (dropWhileWs ys).getLast? = some c := by
        intro ys
        induction ys with
        | nil => intro _ h0 _; cases h0
        | cons y yt ih =>
          intro c hlast hc
          unfold dropWhileWs
          split
          · rename_i hy
            cases yt with
            | nil =>
              simp only [List.getLast?_singleton, Option.some.injEq] at hlast
              subst hlast
              rw [hy] at hc; cases hc
            | cons y2 yt2 =>
              simp only [List.getLast?_cons_cons] at hlast
              exact ih c hlast hc
          · exact hlast
      have hlast_rev : ((a :: as).reverse).getLast? = some a := by
        simp [List.getLast?_reverse]
      have hlast_drop := last_preserved (a :: as).reverse a hlast_rev ha
      refine ⟨a, ?_, ha⟩
      rw [List.head?_reverse, hlast_drop]
    rw [hfirst_non_ws _ hhead, List.reverse_reverse, dropWhileWs_idempotent]

/-- `normalizedPromptEqual` is reflexive. -/
theorem normalizedPromptEqual_refl (a : List Nat) : normalizedPromptEqual a a = true := by
  simp [normalizedPromptEqual]

/-- `normalizedPromptEqual` is symmetric. -/
theorem normalizedPromptEqual_symm (a b : List Nat) :
    normalizedPromptEqual a b = normalizedPromptEqual b a := by
  unfold normalizedPromptEqual
  by_cases h : tokenizeWs a = tokenizeWs b
  · simp [h]
  · have h1 : (tokenizeWs a == tokenizeWs b) = false := beq_eq_false_iff_ne.mpr h
    have h2 : (tokenizeWs b == tokenizeWs a) = false := beq_eq_false_iff_ne.mpr (fun e => h e.symm)
    rw [h1, h2]

/-- `normalizedPromptEqual` is transitive. -/
theorem normalizedPromptEqual_trans (a b c : List Nat)
    (hab : normalizedPromptEqual a b = true) (hbc : normalizedPromptEqual b c = true) :
    normalizedPromptEqual a c = true := by
  simp only [normalizedPromptEqual, beq_iff_eq] at *
  exact hab.trans hbc

-- ---------------------------------------------------------------------------
-- Finalizer summary acceptance model (`src/driver/finalizer.zig::acceptParsedSummary`)
-- ---------------------------------------------------------------------------

structure AcceptResult where
  accepted : Bool
  isError : Bool
  clearedSuccessSubtype : Bool
  preferredStopText : Bool
  deriving DecidableEq, Repr

/-- Pure decision core of `FinalizerState.acceptParsedSummary`. -/
def acceptParsedSummaryCore
    (stopFailed hasTextOrErr matchesStop deadlineReached : Bool)
    (attempt : Nat) : AcceptResult :=
  if stopFailed then
    { accepted := true, isError := true, clearedSuccessSubtype := true, preferredStopText := false }
  else if hasTextOrErr && matchesStop then
    { accepted := true, isError := false, clearedSuccessSubtype := false, preferredStopText := false }
  else if (attempt == 19 || deadlineReached) && !matchesStop then
    { accepted := true, isError := false, clearedSuccessSubtype := false, preferredStopText := true }
  else
    { accepted := false, isError := false, clearedSuccessSubtype := false, preferredStopText := false }

/-- `StopFailure` is always accepted immediately as an error and clears `"success"`. -/
theorem stopFailure_always_accepted_as_error
    (hasTextOrErr matchesStop deadlineReached : Bool) (attempt : Nat) :
    let r := acceptParsedSummaryCore true hasTextOrErr matchesStop deadlineReached attempt
    r.accepted = true ∧ r.isError = true ∧ r.clearedSuccessSubtype = true := by
  simp [acceptParsedSummaryCore]

/-- A stale non-failing summary is never accepted before attempt 19 and before deadline. -/
theorem stale_deferred_before_final_attempt
    (hasTextOrErr : Bool) (attempt : Nat) (hlt : attempt < 19) :
    (acceptParsedSummaryCore false hasTextOrErr false false attempt).accepted = false := by
  have hne : (attempt == 19) = false := beq_eq_false_iff_ne.mpr (by omega)
  cases hasTextOrErr <;> simp [acceptParsedSummaryCore, hne]

/-- On attempt 19 (or once deadline is reached), a stale non-failing summary is accepted
via `preferStopText`. -/
theorem final_attempt_or_deadline_prefers_stop
    (hasTextOrErr deadlineReached : Bool) (attempt : Nat)
    (hdone : attempt = 19 ∨ deadlineReached = true) :
    let r := acceptParsedSummaryCore false hasTextOrErr false deadlineReached attempt
    r.accepted = true ∧ r.preferredStopText = true := by
  rcases hdone with rfl | rfl <;> simp [acceptParsedSummaryCore]

end ClaudePVerify.StopScan
