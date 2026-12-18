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
