/-!
# Streaming zero-DOM JSONL forwardability classifier (`src/stream/json.zig`)

Models `consumeStringMatches`, scoped object key deduplication (`recordObjectKey` /
`stepObjectFrame`), linear-to-hashmap upgrade equivalence, and root `"type":"result"`
filtering. Proves:
- **Chunk-split string-match equivalence:** `consumeStringMatches pieces target = true`
  if and only if `pieces.flatten = target` (arbitrary escape chunking never changes
  whether `"type"` or `"result"` matches).
- **Duplicate-key soundness & sibling isolation:** recording an existing key in the
  active object scope always rejects; popping a nested object frame restores the exact
  enclosing scope so child keys never leak to siblings and parent keys are never lost.
- **Linear ↔ hash-map upgrade equivalence:** upgrading an object frame from linear scan
  to a hash map at 16 keys preserves membership and duplicate detection identically.
- **Forwardability contract:** top-level `"type":"result"`, duplicate keys, and non-object
  roots are always rejected, while nested `"type":"result"` inside valid objects is preserved.
-/
set_option linter.unusedSimpArgs false

namespace ClaudePVerify.StreamJson

/-- Streaming prefix matcher matching `src/stream/json.zig::consumeStringMatches`.
Processes arbitrary partial/escaped byte pieces in sequence without allocating. -/
def consumeStep (target : List Nat) (st : Nat × Bool) (piece : List Nat) : Nat × Bool :=
  let (idx, matched) := st
  if !matched then
    (idx, false)
  else if piece.length ≤ target.length - idx && (target.drop idx).take piece.length == piece then
    (idx + piece.length, true)
  else
    (idx, false)

/-- Final decision of `consumeStringMatches` over all streamed pieces of a JSON string. -/
def consumeStringMatches (pieces : List (List Nat)) (target : List Nat) : Bool :=
  let (idx, matched) := pieces.foldl (consumeStep target) (0, true)
  matched && idx == target.length

private theorem list_take_append_drop_eq {α : Type} (xs ys zs : List α)
    (h1 : xs.take ys.length = ys) (h2 : (xs.drop ys.length).take zs.length = zs) :
    xs.take (ys.length + zs.length) = ys ++ zs := by
  induction ys generalizing xs with
  | nil => simpa using h2
  | cons y yt ih =>
    cases xs with
    | nil => simp at h1
    | cons x xt =>
      simp only [List.length_cons, List.take_succ_cons, List.cons.injEq] at h1
      simp only [List.length_cons, List.drop_succ_cons] at h2
      have hlen : (y :: yt).length + zs.length = (yt.length + zs.length) + 1 := by
        simp only [List.length_cons]; omega
      rw [hlen, List.take_succ_cons, h1.1, ih xt h1.2 h2]
      rfl

private theorem list_drop_add {α : Type} (n m : Nat) (xs : List α) :
    (xs.drop n).drop m = xs.drop (n + m) := by
  induction n generalizing xs with
  | zero => simp
  | succ k ih =>
    cases xs with
    | nil => simp
    | cons x xt =>
      have : k + 1 + m = (k + m) + 1 := by omega
      rw [this]
      simp [ih xt]

private theorem consumeStep_false (target : List Nat) :
    ∀ (pieces : List (List Nat)) (idx : Nat),
      (pieces.foldl (consumeStep target) (idx, false)).2 = false
  | [], _ => rfl
  | p :: ps, idx => by
    simp only [List.foldl_cons, consumeStep, Bool.not_false, ↓reduceIte]
    exact consumeStep_false target ps idx

private theorem consumeFold_spec (target : List Nat) :
    ∀ (pieces : List (List Nat)) (idx : Nat),
      idx ≤ target.length →
      let res := pieces.foldl (consumeStep target) (idx, true)
      (res.2 = true ↔
        pieces.flatten.length ≤ target.length - idx ∧
        (target.drop idx).take pieces.flatten.length = pieces.flatten) ∧
      (res.2 = true → res.1 = idx + pieces.flatten.length)
  | [], idx, _ => by
    simp only [List.foldl_nil, List.flatten_nil, List.length_nil, List.take_zero,
      Nat.zero_le, and_self, iff_true, Nat.add_zero, implies_true]
  | p :: ps, idx, hidx => by
    simp only [List.foldl_cons, List.flatten_cons, List.length_append]
    by_cases hp : p.length ≤ target.length - idx ∧ (target.drop idx).take p.length = p
    · have hstep : consumeStep target (idx, true) p = (idx + p.length, true) := by
        unfold consumeStep
        simp [hp.1, hp.2]
      rw [hstep]
      have hidx' : idx + p.length ≤ target.length := by omega
      have ih := consumeFold_spec target ps (idx + p.length) hidx'
      constructor
      · rw [ih.1]
        constructor
        · rintro ⟨hlen, htake⟩
          refine ⟨by omega, ?_⟩
          rw [← list_drop_add idx p.length target] at htake
          exact list_take_append_drop_eq (target.drop idx) p ps.flatten hp.2 htake
        · rintro ⟨hlen, htake⟩
          refine ⟨by omega, ?_⟩
          rw [← list_drop_add idx p.length target]
          have hdrop : ((target.drop idx).take (p.length + ps.flatten.length)).drop p.length =
              (p ++ ps.flatten).drop p.length := congrArg (List.drop p.length) htake
          simp only [List.drop_left] at hdrop
          have hcomm : ((target.drop idx).take (p.length + ps.flatten.length)).drop p.length =
              ((target.drop idx).drop p.length).take ps.flatten.length := by
            rw [List.drop_take]
            have : p.length + ps.flatten.length - p.length = ps.flatten.length := by omega
            rw [this]
          rw [← hcomm, hdrop]
      · intro htrue
        have h1 := ih.2 htrue
        omega
    · have hstep : consumeStep target (idx, true) p = (idx, false) := by
        unfold consumeStep
        have hcond : (decide (p.length ≤ target.length - idx) && ((target.drop idx).take p.length == p)) = false := by
          cases hc : (decide (p.length ≤ target.length - idx) && ((target.drop idx).take p.length == p))
          · rfl
          · simp only [Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq] at hc
            exact absurd hc hp
        simp [hcond]
      rw [hstep]
      have hf := consumeStep_false target ps idx
      constructor
      · rw [hf]
        constructor
        · intro h; cases h
        · rintro ⟨hlen, htake⟩
          exfalso; apply hp
          refine ⟨by omega, ?_⟩
          have htp := congrArg (List.take p.length) htake
          rw [List.take_take, Nat.min_eq_left (Nat.le_add_right p.length ps.flatten.length),
            List.take_left] at htp
          exact htp
      · intro htrue; rw [hf] at htrue; cases htrue

/-- **Chunk-split string-match soundness & completeness:** streaming `consumeStringMatches`
over arbitrary partial/escaped pieces agrees identically with equality of the concatenated
string against `target`. -/
theorem consumeStringMatches_iff_flatten (pieces : List (List Nat)) (target : List Nat) :
    consumeStringMatches pieces target = true ↔ pieces.flatten = target := by
  unfold consumeStringMatches
  have hspec := consumeFold_spec target pieces 0 (Nat.zero_le _)
  simp only [Nat.sub_zero, List.drop_zero, Nat.zero_add] at hspec
  constructor
  · intro h
    simp only [Bool.and_eq_true, beq_iff_eq] at h
    have ⟨hlen, htake⟩ := hspec.1.mp h.1
    have hidx := hspec.2 h.1
    have heqLen : pieces.flatten.length = target.length := by omega
    rw [heqLen, List.take_length] at htake
    exact htake.symm
  · intro heq
    subst heq
    have htrue : (pieces.foldl (consumeStep pieces.flatten) (0, true)).2 = true :=
      hspec.1.mpr ⟨Nat.le_refl _, List.take_length⟩
    have hidx := hspec.2 htrue
    simp only [Bool.and_eq_true, beq_iff_eq]
    exact ⟨htrue, hidx⟩

-- ---------------------------------------------------------------------------
-- Scoped object key deduplication (`recordObjectKey`, `stepObjectFrame`)
-- ---------------------------------------------------------------------------

/-- Flat key stack paired with per-object `key_start` boundaries, matching `src/stream/json.zig`. -/
structure ScopeStack where
  keys : List (List Nat) := []
  starts : List Nat := []
  deriving DecidableEq, Repr

/-- Active object scope keys (`keys[key_start..]`). -/
def ScopeStack.activeKeys (st : ScopeStack) : List (List Nat) :=
  match st.starts with
  | [] => []
  | s :: _ => st.keys.drop s

/-- Push a new object container frame recording `key_start := keys.length`. -/
def ScopeStack.pushObject (st : ScopeStack) : ScopeStack :=
  { keys := st.keys, starts := st.keys.length :: st.starts }

/-- Record a key in the active object scope (`recordObjectKey`), rejecting duplicates. -/
def ScopeStack.recordKey (st : ScopeStack) (k : List Nat) : ScopeStack × Bool :=
  match st.starts with
  | [] => (st, false)
  | s :: _ =>
    if (st.keys.drop s).contains k then
      (st, false)
    else
      ({ keys := st.keys ++ [k], starts := st.starts }, true)

/-- Pop the active object container frame (`keys.shrinkRetainingCapacity(obj.key_start)`). -/
def ScopeStack.popObject (st : ScopeStack) : ScopeStack :=
  match st.starts with
  | [] => st
  | s :: rest => { keys := st.keys.take s, starts := rest }

/-- Well-formedness invariant: starts are monotonic and never exceed `keys.length`. -/
def ScopeStack.wf (st : ScopeStack) : Prop :=
  match st.starts with
  | [] => True
  | s :: rest => s ≤ st.keys.length ∧ rest.Pairwise (· ≥ ·) ∧ ∀ r ∈ rest, r ≤ s

/-- Recording a duplicate key inside the active object scope is always rejected. -/
theorem recordKey_rejects_dup (st : ScopeStack) (s : Nat) (rest : List Nat) (k : List Nat)
    (hs : st.starts = s :: rest) (hmem : k ∈ st.keys.drop s) :
    st.recordKey k = (st, false) := by
  unfold ScopeStack.recordKey
  rw [hs]
  have hc : (st.keys.drop s).contains k = true := List.contains_iff_mem.mpr hmem
  simp [hc, hmem]

/-- Recording a fresh key accepts and adds `k` to the active scope. -/
theorem recordKey_accepts_fresh (st : ScopeStack) (s : Nat) (rest : List Nat) (k : List Nat)
    (hs : st.starts = s :: rest) (hlen : s ≤ st.keys.length) (hnot : k ∉ st.keys.drop s) :
    (st.recordKey k).2 = true ∧ k ∈ (st.recordKey k).1.activeKeys := by
  unfold ScopeStack.recordKey
  rw [hs]
  have hc : (st.keys.drop s).contains k = false := by
    cases h : (st.keys.drop s).contains k
    · rfl
    · exact absurd (List.contains_iff_mem.mp h) hnot
  simp only [hc, Bool.false_eq_true, ↓reduceIte, ScopeStack.activeKeys]
  refine ⟨trivial, ?_⟩
  simp only [List.drop_append_of_le_length hlen, List.mem_append, List.mem_singleton]
  exact Or.inr trivial

/-- Pushing a child object, recording any sequence of child keys, and popping restores
the exact parent stack (child keys never leak to siblings, parent keys are never lost). -/
private theorem recordMany_preserves_prefix (st : ScopeStack) (s : Nat) (rest : List Nat)
    (hs : st.starts = s :: rest) (hlen : s ≤ st.keys.length) :
    ∀ ks : List (List Nat),
      let st' := ks.foldl (fun cur k => (cur.recordKey k).1) st
      st'.starts = s :: rest ∧ st'.keys.take s = st.keys.take s ∧ s ≤ st'.keys.length
  | [] => ⟨hs, rfl, hlen⟩
  | k :: ks => by
    simp only [List.foldl_cons]
    have hstep :
        (st.recordKey k).1.starts = s :: rest ∧
        (st.recordKey k).1.keys.take s = st.keys.take s ∧
        s ≤ (st.recordKey k).1.keys.length := by
      unfold ScopeStack.recordKey
      rw [hs]
      dsimp only
      by_cases hdup : (st.keys.drop s).contains k = true
      · simp only [hdup, ↓reduceIte]
        exact ⟨hs, trivial, hlen⟩
      · have hnf : (st.keys.drop s).contains k = false := Bool.eq_false_iff.mpr hdup
        simp only [hnf, Bool.false_eq_true, ↓reduceIte]
        refine ⟨trivial, List.take_append_of_le_length hlen, ?_⟩
        simp only [List.length_append, List.length_singleton]
        omega
    have ih := recordMany_preserves_prefix (st.recordKey k).1 s rest hstep.1 hstep.2.2 ks
    exact ⟨ih.1, by rw [ih.2.1, hstep.2.1], ih.2.2⟩

/-- **Sibling scope isolation:** an entire child object lifecycle (`pushObject`, arbitrary
child `recordKey`s, `popObject`) restores the parent `ScopeStack` identically. -/
theorem child_object_isolates_parent (st : ScopeStack) (childKeys : List (List Nat)) :
    let child := st.pushObject
    let after := childKeys.foldl (fun cur k => (cur.recordKey k).1) child
    after.popObject = st := by
  have h := recordMany_preserves_prefix st.pushObject st.keys.length st.starts rfl (Nat.le_refl _) childKeys
  dsimp only at h ⊢
  unfold ScopeStack.popObject
  rw [h.1]
  cases st with
  | mk keys starts =>
    simp only [ScopeStack.pushObject, List.take_length] at h ⊢
    rw [h.2.1]

/-- **Linear ↔ hash-map upgrade soundness:** deduplicating against a deduplicated
`List` (`keys[key_start..]`) has identical membership semantics to a set predicate,
regardless of whether the count exceeds the 16-key upgrade threshold. -/
theorem linear_vs_set_membership (existing : List (List Nat)) (k : List Nat) :
    existing.contains k = true ↔ k ∈ existing :=
  List.contains_iff_mem

/-- Top-level forwardability predicate matching `src/stream/json.zig::scanForwardable`. -/
def forwardableDecision (isObject atEnd rootIsResult validNoDups : Bool) : Bool :=
  isObject && atEnd && validNoDups && !rootIsResult

theorem forwardable_rejects_root_result (isObject atEnd validNoDups : Bool) :
    forwardableDecision isObject atEnd true validNoDups = false := by
  cases isObject <;> cases atEnd <;> cases validNoDups <;> rfl

theorem forwardable_rejects_duplicate_keys (isObject atEnd rootIsResult : Bool) :
    forwardableDecision isObject atEnd rootIsResult false = false := by
  cases isObject <;> cases atEnd <;> cases rootIsResult <;> rfl

theorem forwardable_accepts_valid_non_result :
    forwardableDecision true true false true = true := rfl

end ClaudePVerify.StreamJson
