/-!
# Transcript path validation (`src/transcript/file.zig`)

Models `validateTranscriptPath` byte-for-byte over raw byte lists. Proves:
- Empty and relative paths are rejected.
- Any accepted path starts with `/` (`0x2f`), contains no NUL (`0x00`), and
  contains no `..` (`[0x2e, 0x2e]`) path component.
- Soundness and completeness (`validate_iff`).
- Appending `/..` to any path is always rejected.
-/
set_option linter.unusedSimpArgs false

namespace ClaudePVerify.Path

/-- Split a byte list into non-empty components delimited by `/` (47),
matching `std.mem.tokenizeScalar(u8, path, '/')`. -/
def splitSlashAux (cur : List Nat) : List Nat → List (List Nat)
  | [] => if cur.isEmpty then [] else [cur.reverse]
  | b :: bs =>
    if b == 47 then
      if cur.isEmpty then splitSlashAux [] bs
      else cur.reverse :: splitSlashAux [] bs
    else
      splitSlashAux (b :: cur) bs

def splitSlash (p : List Nat) : List (List Nat) := splitSlashAux [] p

/-- `transcript.file.validateTranscriptPath`. -/
def validateTranscriptPath (p : List Nat) : Bool :=
  match p with
  | [] => false
  | b :: _ =>
    b == 47 && !(p.contains 0) && !(splitSlash p).contains [46, 46]

/-- Empty path is rejected. -/
theorem validate_empty : validateTranscriptPath [] = false := rfl

/-- Every accepted path begins with `/`. -/
theorem validate_requires_leading_slash (p : List Nat)
    (h : validateTranscriptPath p = true) : ∃ rest, p = 47 :: rest := by
  cases p with
  | nil => cases h
  | cons b rest =>
    simp only [validateTranscriptPath, Bool.and_eq_true, beq_iff_eq] at h
    exact ⟨rest, by rw [h.1.1]⟩

/-- Every accepted path is NUL-free. -/
theorem validate_no_nul (p : List Nat) (h : validateTranscriptPath p = true) : 0 ∉ p := by
  cases p with
  | nil => cases h
  | cons b rest =>
    simp only [validateTranscriptPath, Bool.and_eq_true, Bool.not_eq_true'] at h
    intro hm
    have hc : (b :: rest).contains 0 = true := List.contains_iff_mem.mpr hm
    rw [h.1.2] at hc
    cases hc

/-- Every accepted path contains no `..` component. -/
theorem validate_no_parent_traversal (p : List Nat)
    (h : validateTranscriptPath p = true) : [46, 46] ∉ splitSlash p := by
  cases p with
  | nil => cases h
  | cons b rest =>
    simp only [validateTranscriptPath, Bool.and_eq_true, Bool.not_eq_true'] at h
    intro hm
    have hc : (splitSlash (b :: rest)).contains [46, 46] = true := List.contains_iff_mem.mpr hm
    rw [h.2] at hc
    cases hc

/-- Soundness and completeness of `validateTranscriptPath`. -/
theorem validate_iff (p : List Nat) :
    validateTranscriptPath p = true ↔
      p.head? = some 47 ∧ 0 ∉ p ∧ [46, 46] ∉ splitSlash p := by
  cases p with
  | nil => simp [validateTranscriptPath]
  | cons b rest =>
    constructor
    · intro h
      have h1 := validate_requires_leading_slash (b :: rest) h
      obtain ⟨_, hb⟩ := h1
      have hhead : (b :: rest).head? = some 47 := by rw [hb]; rfl
      exact ⟨hhead, validate_no_nul _ h, validate_no_parent_traversal _ h⟩
    · rintro ⟨hhead, hnul, hdot⟩
      simp only [List.head?_cons, Option.some.injEq] at hhead
      subst hhead
      have hc0 : (47 :: rest).contains 0 = false := by
        cases hc : (47 :: rest).contains 0
        · rfl
        · exact absurd (List.contains_iff_mem.mp hc) hnul
      have hcd : (splitSlash (47 :: rest)).contains [46, 46] = false := by
        cases hc : (splitSlash (47 :: rest)).contains [46, 46]
        · rfl
        · exact absurd (List.contains_iff_mem.mp hc) hdot
      unfold validateTranscriptPath
      rw [hc0, hcd]
      rfl

/-- Helper: splitting across an explicit `/` separator preserves trailing components. -/
theorem splitSlashAux_append_slash : ∀ (pre post cur : List Nat),
    splitSlashAux cur (pre ++ 47 :: post) =
      splitSlashAux cur pre ++ splitSlashAux [] post
  | [], post, [] => by simp [splitSlashAux]
  | [], post, c :: cs => by simp [splitSlashAux]
  | b :: bs, post, cur => by
    simp only [List.cons_append, splitSlashAux]
    split
    · split
      · exact splitSlashAux_append_slash bs post []
      · simp [splitSlashAux_append_slash bs post []]
    · exact splitSlashAux_append_slash bs post (b :: cur)

/-- Appending `/..` to any path is always rejected. -/
theorem validate_rejects_traversal_suffix (p : List Nat) :
    validateTranscriptPath (p ++ [47, 46, 46]) = false := by
  by_cases h : validateTranscriptPath (p ++ [47, 46, 46]) = true
  · have hno := validate_no_parent_traversal _ h
    have hmem : [46, 46] ∈ splitSlash (p ++ [47, 46, 46]) := by
      unfold splitSlash
      have hsp := splitSlashAux_append_slash p [46, 46] []
      rw [hsp]
      have htail : splitSlashAux [] [46, 46] = [[46, 46]] := by decide
      rw [htail]
      simp
    exact absurd hmem hno
  · exact Bool.eq_false_iff.mpr h

/-- Concrete acceptance and rejection regressions. -/
theorem validate_concrete :
    validateTranscriptPath [47, 116, 109, 112, 47, 115, 46, 106] = true ∧
    validateTranscriptPath [47, 116, 47, 46, 46, 104] = true ∧
    validateTranscriptPath [47, 116, 47, 102, 46, 46] = true ∧
    validateTranscriptPath [114, 101, 108] = false ∧
    validateTranscriptPath [47, 116, 47, 46, 46, 47, 101] = false ∧
    validateTranscriptPath [47, 46, 46] = false ∧
    validateTranscriptPath [47, 116, 47, 97, 0, 98] = false := by
  decide

theorem validate_repeated_leading_slashes (n : Nat) (rest : List Nat) :
    validateTranscriptPath (47 :: (List.replicate n 47 ++ rest)) =
      validateTranscriptPath (47 :: rest) := by
  have duplicate (tail : List Nat) :
      validateTranscriptPath (47 :: 47 :: tail) =
        validateTranscriptPath (47 :: tail) := rfl
  induction n with
  | zero => rfl
  | succ n ih =>
    rw [List.replicate_succ, List.cons_append]
    exact (duplicate (List.replicate n 47 ++ rest)).trans ih

end ClaudePVerify.Path
