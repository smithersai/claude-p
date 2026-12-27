/-!
# Streaming DEC / XTerm query decoder (`src/terminal.zig`)

Models `DecDecoder.feed` and `DecDecoder.reply` byte-for-byte. Proves:
- **Bounded carry:** `carry.length ≤ 32` is preserved across every byte and chunk.
- **Chunk-split invariance:** feeding `xs ++ ys` produces the exact same decoder
  state and reply bytes as feeding `xs` then `ys`.
- **No-ESC silence:** when `carry = []` and `0x1b ∉ xs`, `feed` leaves `carry`
  empty and emits nothing — justifying the SIMD `0x1b` fast-skip in `src/terminal.zig`.
- **Query soundness & overlong recovery:** every documented Ink startup query
  receives its exact reply, and overlong CSIs reset cleanly without dropping
  later queries.
-/
set_option linter.unusedSimpArgs false

namespace ClaudePVerify.Terminal

/-- Maximum pending CSI buffer size (`DecDecoder.carry.len`). -/
def carryCap : Nat := 32

/-- Decimal ASCII bytes of a natural number (matching `std.fmt` `{d}`). -/
def natDigitsAux : Nat → Nat → List Nat
  | 0, n => [48 + n % 10]
  | fuel + 1, n =>
    if n < 10 then [48 + n]
    else natDigitsAux fuel (n / 10) ++ [48 + n % 10]

def natDigits (n : Nat) : List Nat := natDigitsAux n n

/-- ASCII bytes of a string literal (for reply constants). -/
def asciiBytes (s : String) : List Nat := s.toList.map Char.toNat

/-- `DecDecoder.reply`: exact bytes appended for a completed CSI sequence. -/
def reply (rows cols : Nat) (body : List Nat) (final : Nat) : List Nat :=
  let privateGt := body.head? == some 62
  let params := if privateGt then body.tail else body
  let defaultParam := params == [] || params == [48]
  if final == 99 then -- 'c'
    if !defaultParam then []
    else if privateGt then [27, 91, 62, 48, 59, 48, 59, 48, 99] -- ESC [ > 0 ; 0 ; 0 c
    else [27, 91, 63, 49, 59, 50, 99]                           -- ESC [ ? 1 ; 2 c
  else if final == 110 then -- 'n'
    if !privateGt && params == [54] then [27, 91, 49, 59, 49, 82] -- ESC [ 1 ; 1 R
    else []
  else if final == 113 then -- 'q'
    if privateGt && defaultParam then
      -- ESC P > | c l a u d e - p ESC \
      [27, 80, 62, 124, 99, 108, 97, 117, 100, 101, 45, 112, 27, 92]
    else []
  else if final == 116 then -- 't'
    if !privateGt && params == [49, 56] then
      [27, 91, 56, 59] ++ natDigits rows ++ [59] ++ natDigits cols ++ [116]
    else []
  else []

/-- Decoder state mirroring `DecDecoder`. -/
structure State where
  carry : List Nat := []
  rows : Nat := 40
  cols : Nat := 120
  deriving DecidableEq, Repr

/-- Last byte of a list, or 0 if empty. -/
def lastByte : List Nat → Nat
  | [] => 0
  | [x] => x
  | _ :: xs => lastByte xs

/-- One byte transition of `DecDecoder.feed`. -/
def stepByte (s : State) (b : Nat) : State × List Nat :=
  if s.carry.length == 0 then
    if b == 27 then ({ s with carry := [27] }, [])
    else (s, [])
  else if s.carry.length == 1 then
    if b == 91 then ({ s with carry := [27, 91] }, [])
    else if b == 27 then (s, [])
    else ({ s with carry := [] }, [])
  else
    let last := lastByte s.carry
    let inInter := s.carry.length > 2 && last ≥ 32 && last ≤ 47
    let isParam := b ≥ 48 && b ≤ 63 && !inInter
    let isInter := b ≥ 32 && b ≤ 47
    if isParam || isInter then
      if s.carry.length == carryCap then ({ s with carry := [] }, [])
      else ({ s with carry := s.carry ++ [b] }, [])
    else
      let body := s.carry.drop 2
      let nextCarry := if b == 27 then [27] else []
      ({ s with carry := nextCarry }, reply s.rows s.cols body b)

/-- Streaming `DecDecoder.feed`: final state and accumulated reply bytes. -/
def feed (s : State) : List Nat → State × List Nat
  | [] => (s, [])
  | b :: bs =>
    let r1 := stepByte s b
    let r2 := feed r1.1 bs
    (r2.1, r1.2 ++ r2.2)

/-- `stepByte` preserves window dimensions. -/
theorem stepByte_preserves_dims (s : State) (b : Nat) :
    (stepByte s b).1.rows = s.rows ∧ (stepByte s b).1.cols = s.cols := by
  unfold stepByte
  split
  · split <;> simp
  · split
    · split
      · simp
      · split <;> simp
    · dsimp only
      split
      · split <;> simp
      · simp

/-- `feed` preserves window dimensions across any input chunk. -/
theorem feed_preserves_dims : ∀ (xs : List Nat) (s : State),
    (feed s xs).1.rows = s.rows ∧ (feed s xs).1.cols = s.cols
  | [], _ => ⟨rfl, rfl⟩
  | b :: bs, s => by
    have h1 := stepByte_preserves_dims s b
    have h2 := feed_preserves_dims bs (stepByte s b).1
    simp only [feed, h2.1, h2.2, h1.1, h1.2, and_self]

/-- `stepByte` keeps `carry.length ≤ 32`. -/
theorem stepByte_carry_le (s : State) (b : Nat) (h : s.carry.length ≤ carryCap) :
    (stepByte s b).1.carry.length ≤ carryCap := by
  unfold stepByte carryCap at *
  split
  · split <;> simp [h]
  · split
    · split
      · simp
      · split <;> simp [h]
    · dsimp only
      split
      · split
        · simp
        · rename_i hne
          simp only [beq_iff_eq] at hne
          simp only [List.length_append, List.length_cons, List.length_nil]
          omega
      · split <;> simp

/-- **Bounded carry.** `DecDecoder.feed` never exceeds the 32-byte carry buffer. -/
theorem feed_carry_le : ∀ (xs : List Nat) (s : State),
    s.carry.length ≤ carryCap → (feed s xs).1.carry.length ≤ carryCap
  | [], _, h => h
  | b :: bs, s, h => feed_carry_le bs (stepByte s b).1 (stepByte_carry_le s b h)

/-- **Chunk-split invariance.** Feeding `xs ++ ys` in one call produces the exact
same final decoder state and emitted reply bytes as feeding `xs` then `ys`. -/
theorem feed_append : ∀ (xs ys : List Nat) (s : State),
    feed s (xs ++ ys) =
      let r1 := feed s xs
      let r2 := feed r1.1 ys
      (r2.1, r1.2 ++ r2.2)
  | [], ys, s => by simp [feed]
  | b :: bs, ys, s => by
    simp only [List.cons_append, feed, feed_append bs ys (stepByte s b).1, List.append_assoc]

/-- **No-ESC fast-skip soundness.** Starting from an empty carry, any chunk
containing no `ESC` (`0x1b`) leaves the state unchanged and emits nothing.
Justifies the SIMD `std.mem.indexOfScalarPos(..., 0x1b)` fast-skip in `src/terminal.zig`. -/
theorem feed_no_esc_silent : ∀ (xs : List Nat) (s : State),
    s.carry = [] → 27 ∉ xs → feed s xs = (s, [])
  | [], _, _, _ => rfl
  | b :: bs, s, hc, hne => by
    have hb : b ≠ 27 := fun e => hne (by simp [e])
    have hbs : 27 ∉ bs := fun e => hne (by simp [e])
    have hstep : stepByte s b = (s, []) := by
      unfold stepByte
      simp [hc, hb]
    simp only [feed, hstep, feed_no_esc_silent bs s hc hbs, List.nil_append]

/-- Pending input can only be ESC or a CSI prefix containing parameter
and intermediate bytes. The empty list denotes an idle decoder. -/
def Pending (xs : List Nat) : Prop :=
  xs = [] ∨ xs = [27] ∨
    ∃ body, xs = 27 :: 91 :: body ∧ ∀ b ∈ body, 32 ≤ b ∧ b ≤ 63

theorem stepByte_pending (s : State) (b : Nat) (ok : Pending s.carry) :
    Pending (stepByte s b).1.carry := by
  rcases ok with idle | esc | ⟨body, csi, good⟩
  · simp [stepByte, idle]
    split <;> simp [Pending, idle]
  · simp [stepByte, esc]
    split
    · exact Or.inr (Or.inr ⟨[], rfl, by simp⟩)
    · split <;> simp [Pending, esc]
  · simp only [stepByte, csi, List.length_cons, Nat.add_eq_zero_iff, beq_iff_eq]
    rw [ite_eq_right (by omega), ite_eq_right (by omega)]
    split
    · rename_i accepted
      split
      · exact Or.inl rfl
      · refine Or.inr (Or.inr ⟨body ++ [b], rfl, ?_⟩)
        intro x hx
        simp only [List.mem_append, List.mem_singleton] at hx
        rcases hx with old | rfl
        · exact good _ old
        · simp at accepted
          omega
    · split <;> simp [Pending]

theorem feed_pending (s : State) (xs : List Nat) (ok : Pending s.carry) :
    Pending (feed s xs).1.carry := by
  induction xs generalizing s with
  | nil => exact ok
  | cons b bs ih => exact ih _ (stepByte_pending s b ok)

/-- One step can discard a prefix but can never invent a pending byte. -/
theorem stepByte_suffix (s : State) (b : Nat) (ok : Pending s.carry) :
    ∃ used, s.carry ++ [b] = used ++ (stepByte s b).1.carry := by
  rcases ok with idle | esc | ⟨body, csi, _⟩
  · by_cases h : b = 27
    · exact ⟨[], by simp [stepByte, idle, h]⟩
    · exact ⟨[b], by simp [stepByte, idle, h]⟩
  · by_cases h : b = 91
    · exact ⟨[], by simp [stepByte, esc, h]⟩
    · by_cases e : b = 27
      · exact ⟨[27], by simp [stepByte, esc, e]⟩
      · exact ⟨[27, b], by simp [stepByte, esc, h, e]⟩
  · simp only [stepByte, csi, List.length_cons, beq_iff_eq]
    rw [ite_eq_right (by omega), ite_eq_right (by omega)]
    split
    · split
      · exact ⟨_, (List.append_nil _).symm⟩
      · exact ⟨[], rfl⟩
    · by_cases h : b = 27
      · exact ⟨27 :: 91 :: body, by simp [h]⟩
      · exact ⟨27 :: 91 :: body ++ [b], by simp [h]⟩

/-- Across an arbitrary read, carry remains an unmodified suffix of the
previous carry followed by exactly the bytes read. -/
theorem feed_suffix (s : State) (xs : List Nat) (ok : Pending s.carry) :
    ∃ used, s.carry ++ xs = used ++ (feed s xs).1.carry := by
  induction xs generalizing s with
  | nil => exact ⟨[], List.append_nil _⟩
  | cons b bs ih =>
    obtain ⟨u, hu⟩ := stepByte_suffix s b ok
    obtain ⟨v, hv⟩ := ih _ (stepByte_pending s b ok)
    refine ⟨u ++ v, ?_⟩
    calc
      _ = (s.carry ++ [b]) ++ bs := by simp
      _ = _ := by rw [hu, List.append_assoc, hv, List.append_assoc]; rfl

/-- An ESC always restarts a reachable decoder without emitting a reply. -/
theorem stepByte_esc (s : State) (ok : Pending s.carry) :
    stepByte s 27 = ({s with carry := [27]}, []) := by
  rcases ok with idle | esc | ⟨body, csi, _⟩
  · simp [stepByte, idle]
  · cases s
    simp_all [stepByte]
  · simp [stepByte, csi, reply]

/-- No unfinished prefix can consume an ESC or change how the following
bytes are decoded. All replies completed before the ESC are retained. -/
theorem feed_esc_restart (s : State) (xs ys : List Nat) (idle : s.carry = []) :
    feed s (xs ++ 27 :: ys) =
      let before := feed s xs
      let after := feed s (27 :: ys)
      (after.1, before.2 ++ after.2) := by
  have ok : Pending s.carry := Or.inl idle
  have dims := feed_preserves_dims xs s
  have same : {(feed s xs).1 with carry := [27]} = {s with carry := [27]} := by
    simp only [dims.1, dims.2]
  rw [feed_append]
  simp only [feed, stepByte_esc _ (feed_pending _ _ ok), stepByte_esc _ ok, same]

/-- Every documented Ink startup query produces its exact reply. -/
theorem documented_queries_exact :
    (feed {} [27, 91, 99]).2 = [27, 91, 63, 49, 59, 50, 99] ∧
    (feed {} [27, 91, 48, 99]).2 = [27, 91, 63, 49, 59, 50, 99] ∧
    (feed {} [27, 91, 62, 99]).2 = [27, 91, 62, 48, 59, 48, 59, 48, 99] ∧
    (feed {} [27, 91, 62, 48, 99]).2 = [27, 91, 62, 48, 59, 48, 59, 48, 99] ∧
    (feed {} [27, 91, 54, 110]).2 = [27, 91, 49, 59, 49, 82] ∧
    (feed {} [27, 91, 62, 113]).2 = [27, 80, 62, 124, 99, 108, 97, 117, 100, 101, 45, 112, 27, 92] ∧
    (feed {} [27, 91, 62, 48, 113]).2 = [27, 80, 62, 124, 99, 108, 97, 117, 100, 101, 45, 112, 27, 92] ∧
    (feed {} [27, 91, 49, 56, 116]).2 = [27, 91, 56, 59, 52, 48, 59, 49, 50, 48, 116] := by
  decide

/-- An ESC interrupting an incomplete CSI starts a fresh query cleanly. -/
theorem esc_interrupts_csi :
    (feed {} [27, 91, 54, 27, 91, 99]).2 = [27, 91, 63, 49, 59, 50, 99] ∧
    (feed {} [27, 27, 91, 54, 110]).2 = [27, 91, 49, 59, 49, 82] := by
  decide

/-- An overlong CSI resets the carry buffer and still answers a subsequent query. -/
theorem overlong_csi_recovers :
    let overlong := [27, 91] ++ List.replicate 35 48 ++ [99, 27, 91, 99]
    (feed {} overlong).2 = [27, 91, 63, 49, 59, 50, 99] ∧
    (feed {} overlong).1.carry = [] := by
  decide

end ClaudePVerify.Terminal
