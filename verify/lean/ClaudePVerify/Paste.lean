/-!
# Bracketed-paste framing (`src/driver/paste.zig`)

`PasteChunker.next` copies prompt bytes into PTY chunks and tracks how many
leading bytes of the end-of-paste marker `ESC [ 2 0 1 ~` the emitted stream
ends with. It drops the `~` that would complete the marker, so a prompt can
never close the bracketed paste early and have its tail typed as keystrokes.

Chunk boundaries do not affect the byte stream because the match state lives
in the chunker, so the model is one function over the whole prompt.
-/
set_option linter.unusedSimpArgs false

namespace ClaudePVerify.Paste

/-- The end-of-paste marker `paste_end = "\x1b[201~"`. -/
def marker : List Nat := [27, 91, 50, 48, 49, 126]

/-- `paste_end[m]`, the byte that extends a match of length `m`. -/
def expect : Nat → Nat
  | 0 => 27
  | 1 => 91
  | 2 => 50
  | 3 => 48
  | 4 => 49
  | _ => 126

/-- The `end_match` update `PasteChunker.next` applies for an emitted byte. -/
def advance (m b : Nat) : Nat :=
  if b = expect m then m + 1 else if b = 27 then 1 else 0

/-- `PasteChunker.next` skips the byte that would complete the marker. -/
def drops (m b : Nat) : Bool := m == 5 && b == 126

/-- Bytes `PasteChunker` emits for the prompt `xs` starting at `end_match = m`. -/
def emit : Nat → List Nat → List Nat
  | _, [] => []
  | m, b :: bs =>
    match drops m b with
    | true => emit m bs
    | false => b :: emit (advance m b) bs

/-- The terminal's recognizer: true once the stream completes the marker. -/
def accepts : Nat → List Nat → Bool
  | _, [] => false
  | m, b :: bs => if advance m b = 6 then true else accepts (advance m b) bs

/-- An emitted byte keeps `end_match` strictly below the marker length. -/
theorem advance_lt {m b : Nat} (hm : m < 6) (hd : drops m b = false) : advance m b < 6 := by
  have h5 : m = 5 → b ≠ 126 := by
    intro hm5 hb
    subst hm5
    subst hb
    exact absurd hd (by decide)
  unfold advance
  by_cases hb : b = expect m
  · rw [ite_eq_left hb]
    have hne : m ≠ 5 := by
      intro hm5
      subst hm5
      exact h5 rfl hb
    omega
  · rw [ite_eq_right hb]
    by_cases he : b = 27
    · rw [ite_eq_left he]
      omega
    · rw [ite_eq_right he]
      omega

/-- Any byte moves the match state to at most the marker length. -/
theorem advance_le {m : Nat} (b : Nat) (hm : m < 6) : advance m b ≤ 6 := by
  unfold advance
  by_cases hb : b = expect m
  · rw [ite_eq_left hb]
    omega
  · rw [ite_eq_right hb]
    by_cases he : b = 27
    · rw [ite_eq_left he]
      omega
    · rw [ite_eq_right he]
      omega

/-- `ESC` restarts the match at length one from every reachable state. -/
theorem advance_esc {m : Nat} (hm : m < 6) : advance m 27 = 1 := by
  have h : m = 0 ∨ m = 1 ∨ m = 2 ∨ m = 3 ∨ m = 4 ∨ m = 5 := by omega
  rcases h with rfl | rfl | rfl | rfl | rfl | rfl <;> decide

/-- The emitted stream never drives the recognizer to accept. -/
theorem emit_not_accepted : ∀ (xs : List Nat) (m : Nat), m < 6 → accepts m (emit m xs) = false
  | [], _, _ => rfl
  | b :: bs, m, hm => by
    cases hd : drops m b with
    | true => simp [emit, hd, emit_not_accepted bs m hm]
    | false =>
      have hlt := advance_lt hm hd
      have hne : advance m b ≠ 6 := by omega
      simp [emit, hd, accepts, hne, emit_not_accepted bs (advance m b) hlt]

/-- After `ESC`, the rest of the marker is accepted. -/
theorem accepts_marker_tail (post : List Nat) :
    accepts 1 (91 :: 50 :: 48 :: 49 :: 126 :: post) = true := by
  simp [accepts, advance, expect]

/-- The recognizer accepts the marker from every reachable state. -/
theorem accepts_marker {m : Nat} (hm : m < 6) (post : List Nat) :
    accepts m (marker ++ post) = true := by
  have h1 : advance m 27 = 1 := advance_esc hm
  have step : accepts m (27 :: 91 :: 50 :: 48 :: 49 :: 126 :: post) =
      accepts 1 (91 :: 50 :: 48 :: 49 :: 126 :: post) := by
    show (if advance m 27 = 6 then true else
      accepts (advance m 27) (91 :: 50 :: 48 :: 49 :: 126 :: post)) = _
    rw [h1]
    rfl
  show accepts m (27 :: 91 :: 50 :: 48 :: 49 :: 126 :: post) = true
  rw [step]
  exact accepts_marker_tail post

/-- The recognizer is complete: it accepts any stream containing the marker. -/
theorem accepts_of_contains : ∀ (pre : List Nat) (m : Nat), m < 6 → ∀ post : List Nat,
    accepts m (pre ++ marker ++ post) = true
  | [], m, hm, post => by
    show accepts m (marker ++ post) = true
    exact accepts_marker hm post
  | b :: bs, m, hm, post => by
    show (if advance m b = 6 then true else accepts (advance m b) (bs ++ marker ++ post)) = true
    by_cases h6 : advance m b = 6
    · rw [ite_eq_left h6]
    · rw [ite_eq_right h6]
      have hle := advance_le b hm
      exact accepts_of_contains bs (advance m b) (by omega) post

/-- **Paste containment.** No prompt makes the emitted stream contain
`ESC [ 2 0 1 ~`, so only the driver's own trailer ends the bracketed paste. -/
theorem emit_never_contains_marker (xs pre post : List Nat) :
    emit 0 xs ≠ pre ++ marker ++ post := by
  intro h
  have h1 := emit_not_accepted xs 0 (by omega)
  rw [h, accepts_of_contains pre 0 (by omega) post] at h1
  cases h1

/-- The chunker only drops bytes. It never grows the prompt. -/
theorem emit_length_le : ∀ (xs : List Nat) (m : Nat), (emit m xs).length ≤ xs.length
  | [], _ => by simp [emit]
  | b :: bs, m => by
    cases hd : drops m b with
    | true =>
      have ih := emit_length_le bs m
      simp [emit, hd] <;> omega
    | false =>
      have ih := emit_length_le bs (advance m b)
      simp [emit, hd] <;> omega

/-- A prompt with no `ESC` byte reaches the PTY unchanged. -/
theorem emit_identity_without_esc : ∀ xs : List Nat, 27 ∉ xs → emit 0 xs = xs
  | [], _ => rfl
  | b :: bs, h => by
    have hb : b ≠ 27 := by
      intro e
      exact h (by simp [e])
    have hbs : 27 ∉ bs := by
      intro e
      exact h (by simp [e])
    have ha : advance 0 b = 0 := by simp [advance, expect, hb]
    have hd : drops 0 b = false := by simp [drops]
    simp [emit, hd, ha, emit_identity_without_esc bs hbs]

/-- Regression: the embedded marker loses exactly its final `~`. -/
theorem concrete_marker_neutralized :
    emit 0 [104, 27, 91, 50, 48, 49, 126, 105] = [104, 27, 91, 50, 48, 49, 105] ∧
    emit 0 [27, 91, 50, 48, 49, 126, 126, 126] = [27, 91, 50, 48, 49] ∧
    emit 0 [27, 27, 91, 50, 48, 49, 126] = [27, 27, 91, 50, 48, 49] := by
  decide

end ClaudePVerify.Paste
